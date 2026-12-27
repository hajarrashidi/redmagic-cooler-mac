import Foundation
import IOKit

/// Reads Apple-silicon die temperatures (CPU, GPU, SoC, Battery, Storage) and macOS thermal pressure.
///
/// Uses `AppleSMC` directly (without `sudo`) as the primary telemetry source to read the real
/// silicon core sensors (`Te*`/`Tp*` CPU cores, `Tg*` GPU cores, `Ts*` SoC, `TB*T` Battery,
/// `TH0*` Storage). On Apple Silicon (M1–M5+), `IOHID` only exposes PMU controller dies
/// (`PMU tdie*` / `PMU2 tdie*`), which run ~8–11°C cooler than CPU cores and ~20°C+ cooler than
/// GPU cores (`PMU2` is the secondary power IC, not the GPU). `IOHIDEventSystemClient` is kept
/// as a per-category fallback when a Mac does not expose matching SMC keys.
///
/// Reports both component temperatures and an effective driving die temperature (`max(cpu, gpu)`)
/// so the Autopilot and Safety Governor respond proportionally to GPU-heavy workloads (local LLMs,
/// Metal compute, 3D rendering) just as effectively as CPU workloads.
enum ThermalMonitor {

    /// `kIOHIDEventTypeTemperature`.
    private static let temperatureEventType: Int64 = 15

    /// HID usage page/usage that selects the SoC's thermal sensors.
    private static let sensorMatch =
        ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5] as CFDictionary

    /// Plausibility window for a die reading, in °C. Sensors occasionally
    /// return 0 or a garbage spike; those samples are dropped.
    private static let plausibleRange: ClosedRange<Double> = 1...130

    // ── AppleSMC Key Classification & Decoding (Testable Core) ───────────────

    enum SMCCategory: Equatable {
        case cpu
        case gpu
        case soc
        case battery
        case storage
        case intelCPU
        case intelGPU
    }

    static let smcTypeFloat: UInt32 = fourCC("flt ")
    static let smcTypeSP78: UInt32  = fourCC("sp78")

    static func fourCC(_ s: String) -> UInt32 {
        var result: UInt32 = 0
        for b in s.utf8.prefix(4) {
            result = (result << 8) | UInt32(b)
        }
        return result
    }

    static func fromFourCC(_ value: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }

    /// Maps a 4-character AppleSMC temperature key to its hardware category.
    /// Case-sensitive so Apple Silicon silicon-core sensors (`Te*`, `Tp*`, `Tg*`) never
    /// collide with PMU dies (`TPD*`, `TRD*`) or uncalibrated/non-core diodes (`TCMb`, `TVD*`, `Ta*`).
    static func classifySMCKey(_ name: String) -> SMCCategory? {
        guard name.count == 4 else { return nil }
        if name.hasPrefix("Te") || name.hasPrefix("Tp") { return .cpu }
        if name.hasPrefix("Tg") { return .gpu }
        if name.hasPrefix("Ts"), !name.hasSuffix("P") { return .soc }
        if name.hasPrefix("TB"), name.hasSuffix("T") { return .battery }
        if name.hasPrefix("TH0") { return .storage }
        if name == "TC0D" || name == "TC0E" || name == "TC0F" || name == "TC0P" { return .intelCPU }
        if name == "TG0D" || name == "TG0P" { return .intelGPU }
        return nil
    }

    /// Decodes a raw AppleSMC payload (`flt ` little-endian IEEE 754 float or `sp78` big-endian 8.8 fixed-point).
    static func decodeSMCValue(dataType: UInt32, dataSize: UInt32, bytes: [UInt8]) -> Double? {
        if dataType == smcTypeFloat && dataSize == 4 && bytes.count >= 4 {
            let bits = UInt32(bytes[0])
                | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[3]) << 24)
            let value = Double(Float(bitPattern: bits))
            return value.isFinite ? value : nil
        }
        if dataType == smcTypeSP78 && dataSize == 2 && bytes.count >= 2 {
            let raw = Int16(bitPattern: (UInt16(bytes[0]) << 8) | UInt16(bytes[1]))
            return Double(raw) / 256.0
        }
        return nil
    }

    // ── Persistent AppleSMC Client & Key Cache ───────────────────────────────

    private struct SMCKeyDescriptor {
        let key: UInt32
        let dataSize: UInt32
        let dataType: UInt32
    }

    /// ABI-proof 80-byte raw `SMCKeyData_t` transport (offsets verified against AppleSMC kernel ABI:
    /// `key=0`, `dataSize=28`, `dataType=32`, `result=40`, `data8=42`, `data32=44`, `bytes=48..<80`).
    private final class SMCCache {
        private static let structSize = 80
        private static let kernelIndexSMC: UInt32 = 2
        private static let cmdReadKey: UInt8 = 5
        private static let cmdGetKeyFromIndex: UInt8 = 8
        private static let cmdGetKeyInfo: UInt8 = 9

        private let connection: io_connect_t
        let cpuKeys: [SMCKeyDescriptor]
        let gpuKeys: [SMCKeyDescriptor]
        let socKeys: [SMCKeyDescriptor]
        let batteryKeys: [SMCKeyDescriptor]
        let storageKeys: [SMCKeyDescriptor]

        init?() {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
            guard service != 0 else { return nil }
            defer { IOObjectRelease(service) }

            var conn: io_connect_t = 0
            guard IOServiceOpen(service, mach_task_self_, 0, &conn) == kIOReturnSuccess else {
                return nil
            }
            self.connection = conn

            guard let keyCountInfo = Self.getKeyInfo(conn: conn, key: fourCC("#KEY")),
                  let keyCountBytes = Self.readKeyBytes(conn: conn, key: fourCC("#KEY"), dataSize: keyCountInfo.dataSize),
                  keyCountBytes.count >= 4 else {
                IOServiceClose(conn)
                return nil
            }

            let totalKeys = (UInt32(keyCountBytes[0]) << 24)
                | (UInt32(keyCountBytes[1]) << 16)
                | (UInt32(keyCountBytes[2]) << 8)
                | UInt32(keyCountBytes[3])

            var cpu: [SMCKeyDescriptor] = []
            var gpu: [SMCKeyDescriptor] = []
            var soc: [SMCKeyDescriptor] = []
            var bat: [SMCKeyDescriptor] = []
            var ssd: [SMCKeyDescriptor] = []
            var intelCPU: [SMCKeyDescriptor] = []
            var intelGPU: [SMCKeyDescriptor] = []

            for index in 0..<totalKeys {
                guard let key = Self.getKeyAtIndex(conn: conn, index: index) else { continue }
                // Fast prefilter: all temperature keys start with ASCII 'T' (0x54).
                guard ((key >> 24) & 0xff) == 0x54 else { continue }
                let name = fromFourCC(key)
                guard let category = classifySMCKey(name) else { continue }
                guard let info = Self.getKeyInfo(conn: conn, key: key),
                      (info.dataType == smcTypeFloat && info.dataSize == 4)
                        || (info.dataType == smcTypeSP78 && info.dataSize == 2) else {
                    continue
                }
                let descriptor = SMCKeyDescriptor(key: key, dataSize: info.dataSize, dataType: info.dataType)
                switch category {
                case .cpu:      cpu.append(descriptor)
                case .gpu:      gpu.append(descriptor)
                case .soc:      soc.append(descriptor)
                case .battery:  bat.append(descriptor)
                case .storage:  ssd.append(descriptor)
                case .intelCPU: intelCPU.append(descriptor)
                case .intelGPU: intelGPU.append(descriptor)
                }
            }

            self.cpuKeys = cpu.isEmpty ? intelCPU : cpu
            self.gpuKeys = gpu.isEmpty ? intelGPU : gpu
            self.socKeys = soc
            self.batteryKeys = bat
            self.storageKeys = ssd

            if self.cpuKeys.isEmpty && self.gpuKeys.isEmpty && self.socKeys.isEmpty
                && self.batteryKeys.isEmpty && self.storageKeys.isEmpty {
                IOServiceClose(conn)
                return nil
            }

            EventLogger.record(
                "thermal — AppleSMC bound (cpu=\(self.cpuKeys.count), gpu=\(self.gpuKeys.count), soc=\(self.socKeys.count), bat=\(self.batteryKeys.count), ssd=\(self.storageKeys.count))"
            )
        }

        deinit {
            IOServiceClose(connection)
        }

        func averageAndPeak(for descriptors: [SMCKeyDescriptor]) -> (avg: Double?, peak: Double?) {
            guard !descriptors.isEmpty else { return (nil, nil) }
            var sum = 0.0
            var count = 0
            var peak: Double? = nil

            for desc in descriptors {
                guard let bytes = Self.readKeyBytes(conn: connection, key: desc.key, dataSize: desc.dataSize),
                      let celsius = decodeSMCValue(dataType: desc.dataType, dataSize: desc.dataSize, bytes: bytes),
                      plausibleRange.contains(celsius) else { continue }
                sum += celsius
                count += 1
                if peak == nil || celsius > peak! {
                    peak = celsius
                }
            }
            return count > 0 ? (sum / Double(count), peak) : (nil, nil)
        }

        private static func writeUInt32LE(_ value: UInt32, at offset: Int, into buf: inout [UInt8]) {
            buf[offset]     = UInt8(value & 0xff)
            buf[offset + 1] = UInt8((value >> 8) & 0xff)
            buf[offset + 2] = UInt8((value >> 16) & 0xff)
            buf[offset + 3] = UInt8((value >> 24) & 0xff)
        }

        private static func readUInt32LE(at offset: Int, from buf: [UInt8]) -> UInt32 {
            UInt32(buf[offset])
                | (UInt32(buf[offset + 1]) << 8)
                | (UInt32(buf[offset + 2]) << 16)
                | (UInt32(buf[offset + 3]) << 24)
        }

        private static func call(conn: io_connect_t, input: [UInt8]) -> [UInt8]? {
            var output = [UInt8](repeating: 0, count: structSize)
            var outSize = structSize
            let kr = input.withUnsafeBytes { inPtr in
                output.withUnsafeMutableBytes { outPtr in
                    IOConnectCallStructMethod(
                        conn,
                        kernelIndexSMC,
                        inPtr.baseAddress,
                        structSize,
                        outPtr.baseAddress,
                        &outSize
                    )
                }
            }
            guard kr == kIOReturnSuccess, outSize >= structSize, output[40] == 0 else { return nil }
            return output
        }

        private static func getKeyAtIndex(conn: io_connect_t, index: UInt32) -> UInt32? {
            var input = [UInt8](repeating: 0, count: structSize)
            input[42] = cmdGetKeyFromIndex
            writeUInt32LE(index, at: 44, into: &input)
            guard let out = call(conn: conn, input: input) else { return nil }
            return readUInt32LE(at: 0, from: out)
        }

        private static func getKeyInfo(conn: io_connect_t, key: UInt32) -> (dataSize: UInt32, dataType: UInt32)? {
            var input = [UInt8](repeating: 0, count: structSize)
            writeUInt32LE(key, at: 0, into: &input)
            input[42] = cmdGetKeyInfo
            guard let out = call(conn: conn, input: input) else { return nil }
            return (readUInt32LE(at: 28, from: out), readUInt32LE(at: 32, from: out))
        }

        private static func readKeyBytes(conn: io_connect_t, key: UInt32, dataSize: UInt32) -> [UInt8]? {
            guard dataSize > 0, dataSize <= 32 else { return nil }
            var input = [UInt8](repeating: 0, count: structSize)
            writeUInt32LE(key, at: 0, into: &input)
            writeUInt32LE(dataSize, at: 28, into: &input)
            input[42] = cmdReadKey
            guard let out = call(conn: conn, input: input) else { return nil }
            return Array(out[48..<(48 + Int(dataSize))])
        }
    }

    private static var smcInitAttempted = false
    private static var activeSMCCache: SMCCache?

    private static func getOrCreateSMCCache() -> SMCCache? {
        if let existing = activeSMCCache {
            return existing
        }
        guard !smcInitAttempted else { return nil }
        smcInitAttempted = true
        let created = SMCCache()
        activeSMCCache = created
        return created
    }

    // ── Private IOKit IOHID Fallback Binding ─────────────────────────────────

    private typealias CreateFn = @convention(c) (CFAllocator?, UInt32) -> Unmanaged<AnyObject>?
    private typealias MatchFn  = @convention(c) (AnyObject, CFDictionary) -> Void
    private typealias ServicesFn = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias CopyEventFn = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias FloatValueFn = @convention(c) (AnyObject, Int64) -> Double
    private typealias CopyPropertyFn = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?

    private struct HIDSymbols {
        let create: CreateFn
        let setMatching: MatchFn
        let copyServices: ServicesFn
        let copyEvent: CopyEventFn
        let floatValue: FloatValueFn
        let copyProperty: CopyPropertyFn
    }

    /// Resolved once on first fallback use. `nil` when the private symbols are missing.
    private static let symbols: HIDSymbols? = {
        guard let lib = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
            return nil
        }
        func sym(_ name: String) -> UnsafeMutableRawPointer? { dlsym(lib, name) }

        guard let create = sym("IOHIDEventSystemClientCreate"),
              let match = sym("IOHIDEventSystemClientSetMatching"),
              let services = sym("IOHIDEventSystemClientCopyServices"),
              let event = sym("IOHIDServiceClientCopyEvent"),
              let fval = sym("IOHIDEventGetFloatValue"),
              let prop = sym("IOHIDServiceClientCopyProperty") else {
            EventLogger.record("thermal — private IOKit symbols unavailable; IOHID fallback disabled")
            return nil
        }
        return HIDSymbols(
            create: unsafeBitCast(create, to: CreateFn.self),
            setMatching: unsafeBitCast(match, to: MatchFn.self),
            copyServices: unsafeBitCast(services, to: ServicesFn.self),
            copyEvent: unsafeBitCast(event, to: CopyEventFn.self),
            floatValue: unsafeBitCast(fval, to: FloatValueFn.self),
            copyProperty: unsafeBitCast(prop, to: CopyPropertyFn.self)
        )
    }()

    // ── Persistent IOHID Client & Service Cache (Fallback) ───────────────────

    private final class ClientCache {
        let client: AnyObject
        let cpuServices: [AnyObject]
        let gpuServices: [AnyObject]
        let socServices: [AnyObject]
        let batteryServices: [AnyObject]
        let storageServices: [AnyObject]

        init?(symbols: HIDSymbols) {
            guard let clientRef = symbols.create(kCFAllocatorDefault, 0) else { return nil }
            let client = clientRef.takeRetainedValue()
            symbols.setMatching(client, sensorMatch)

            guard let servicesRef = symbols.copyServices(client) else { return nil }
            let sList = servicesRef.takeRetainedValue() as [AnyObject]

            var cpu: [AnyObject] = []
            var gpu: [AnyObject] = []
            var soc: [AnyObject] = []
            var bat: [AnyObject] = []
            var ssd: [AnyObject] = []

            for s in sList {
                guard let nameRef = symbols.copyProperty(s, "Product" as CFString),
                      let name = nameRef.takeRetainedValue() as? String else { continue }
                let n = name.lowercased()
                if name.hasPrefix("PMU tdie") {
                    cpu.append(s)
                } else if name.hasPrefix("PMU2 tdie") {
                    gpu.append(s)
                } else if name.hasPrefix("PMU") {
                    soc.append(s)
                } else if n.contains("battery") || n.contains("gas gauge") {
                    bat.append(s)
                } else if n.contains("nand") || n.contains("ssd") {
                    ssd.append(s)
                }
            }

            self.client = client
            self.cpuServices = cpu
            self.gpuServices = gpu
            self.socServices = soc
            self.batteryServices = bat
            self.storageServices = ssd
        }
    }

    private static var activeCache: ClientCache?

    private static func getOrCreateCache(symbols: HIDSymbols) -> ClientCache? {
        if let existing = activeCache {
            return existing
        }
        let created = ClientCache(symbols: symbols)
        activeCache = created
        return created
    }

    /// Resets both persistent AppleSMC and IOHID caches (e.g. after system wake from sleep).
    static func invalidateCache() {
        activeSMCCache = nil
        smcInitAttempted = false
        activeCache = nil
    }

    // ── Public API ───────────────────────────────────────────────────────────

    struct Reading {
        /// macOS's own thermal pressure level — always available.
        let thermalState: ThermalState
        /// Effective die temperature in °C driving the Autopilot, safety governor and UI.
        /// Evaluated as max(cpuTempC, gpuTempC) on Apple Silicon, ensuring GPU-intensive
        /// tasks (AI inference, Metal rendering, 3D viewports) trigger cooling proportionally.
        let dieTemperatureC: Double?

        /// Mean temperatures by hardware category (°C):
        let cpuTempC: Double?
        let gpuTempC: Double?
        let socTempC: Double?
        let batteryTempC: Double?
        let storageTempC: Double?

        /// Peak/hottest single sensor temperature across all active CPU and GPU dies:
        let peakDieTempC: Double?

        init(thermalState: ThermalState,
             dieTemperatureC: Double?,
             cpuTempC: Double? = nil,
             gpuTempC: Double? = nil,
             socTempC: Double? = nil,
             batteryTempC: Double? = nil,
             storageTempC: Double? = nil,
             peakDieTempC: Double? = nil) {
            self.thermalState = thermalState
            self.dieTemperatureC = dieTemperatureC
            self.cpuTempC = cpuTempC
            self.gpuTempC = gpuTempC
            self.socTempC = socTempC
            self.batteryTempC = batteryTempC
            self.storageTempC = storageTempC
            self.peakDieTempC = peakDieTempC
        }
    }

    /// Samples all hardware thermal signals. Reads real AppleSMC silicon core sensors first,
    /// falling back per category to IOHID only if SMC lacks sensors on the current Mac.
    static func read() -> Reading {
        let state = ThermalState(ProcessInfo.processInfo.thermalState)

        var cpuAvg: Double? = nil
        var cpuPeak: Double? = nil
        var gpuAvg: Double? = nil
        var gpuPeak: Double? = nil
        var socAvg: Double? = nil
        var batAvg: Double? = nil
        var ssdAvg: Double? = nil

        if let smc = getOrCreateSMCCache() {
            (cpuAvg, cpuPeak) = smc.averageAndPeak(for: smc.cpuKeys)
            (gpuAvg, gpuPeak) = smc.averageAndPeak(for: smc.gpuKeys)
            (socAvg, _)       = smc.averageAndPeak(for: smc.socKeys)
            (batAvg, _)       = smc.averageAndPeak(for: smc.batteryKeys)
            (ssdAvg, _)       = smc.averageAndPeak(for: smc.storageKeys)
        }

        // Only open IOHID fallback if any category is missing from AppleSMC.
        if cpuAvg == nil || gpuAvg == nil || socAvg == nil || batAvg == nil || ssdAvg == nil,
           let hid = symbols,
           let cache = getOrCreateCache(symbols: hid) {
            if cpuAvg == nil { (cpuAvg, cpuPeak) = averageAndPeak(for: cache.cpuServices, symbols: hid) }
            if gpuAvg == nil { (gpuAvg, gpuPeak) = averageAndPeak(for: cache.gpuServices, symbols: hid) }
            if socAvg == nil { (socAvg, _)       = averageAndPeak(for: cache.socServices, symbols: hid) }
            if batAvg == nil { (batAvg, _)       = averageAndPeak(for: cache.batteryServices, symbols: hid) }
            if ssdAvg == nil { (ssdAvg, _)       = averageAndPeak(for: cache.storageServices, symbols: hid) }
        }

        // Effective die temperature driving the Autopilot:
        let effectiveDie: Double?
        if let cpu = cpuAvg, let gpu = gpuAvg {
            effectiveDie = max(cpu, gpu)
        } else {
            effectiveDie = cpuAvg ?? gpuAvg
        }

        // Peak sensor across CPU and GPU:
        let peakDie: Double?
        if let cp = cpuPeak, let gp = gpuPeak {
            peakDie = max(cp, gp)
        } else {
            peakDie = cpuPeak ?? gpuPeak
        }

        return Reading(
            thermalState: state,
            dieTemperatureC: effectiveDie,
            cpuTempC: cpuAvg,
            gpuTempC: gpuAvg,
            socTempC: socAvg,
            batteryTempC: batAvg,
            storageTempC: ssdAvg,
            peakDieTempC: peakDie
        )
    }

    private static func averageAndPeak(for services: [AnyObject], symbols: HIDSymbols) -> (avg: Double?, peak: Double?) {
        guard !services.isEmpty else { return (nil, nil) }
        var sum = 0.0
        var count = 0
        var peak: Double? = nil

        for service in services {
            guard let eventRef = symbols.copyEvent(service, temperatureEventType, 0, 0) else { continue }
            let celsius = symbols.floatValue(eventRef.takeRetainedValue(), temperatureEventType << 16)
            guard plausibleRange.contains(celsius) else { continue }

            sum += celsius
            count += 1
            if peak == nil || celsius > peak! {
                peak = celsius
            }
        }
        return count > 0 ? (sum / Double(count), peak) : (nil, nil)
    }
}
