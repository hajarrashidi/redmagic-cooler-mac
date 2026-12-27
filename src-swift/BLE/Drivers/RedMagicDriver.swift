import Foundation
import CoreBluetooth

/// Dedicated driver for the REDMAGIC cooler family — aligned byte-for-byte with
/// official CN Touwan (`cn.nubia.externdevice` V3.4.0.202610301050):
///  - REDMAGIC Magcooler 4 Pro (27W) — `Jacket4ManagerV2`
///  - REDMAGIC Magnetic Cooler 5 Pro (36W) — `Jacket5ManagerV2`
///  - REDMAGIC VC Cooler 6 Pro (36W) — `Jacket6ProManagerV2`
///  - REDMAGIC VC Cooler 6 Pro+ (40W) — `Jacket6ProPlusManagerV2`
///  - REDMAGIC Cryo Cooler 8 Pro (36W) — `Jacket8ProManagerV2`
final class RedMagicDriver: CoolerDriver {

    let profile: DeviceProfile

    let serviceUUID = CBUUID(string: "d52082ad-e805-9f97-9d4e-1c682d9c9ce6")

    // Full 128-bit CBUUIDs (matching cn.nubia.device.bluetooth.jacket.C5204f)
    let coolingModeUUID = CBUUID(string: "00001011-0000-1000-8000-00805f9b34fb")
    let fanSpeedUUID    = CBUUID(string: "00001012-0000-1000-8000-00805f9b34fb")
    let lightModeUUID   = CBUUID(string: "00001013-0000-1000-8000-00805f9b34fb")
    let tempUUID        = CBUUID(string: "00001014-0000-1000-8000-00805f9b34fb")
    let statusUUID      = CBUUID(string: "00001015-0000-1000-8000-00805f9b34fb")
    let overclockUUID   = CBUUID(string: "00001017-0000-1000-8000-00805f9b34fb")
    let autoTempUUID    = CBUUID(string: "00001018-0000-1000-8000-00805f9b34fb")
    let fanRpmUUID      = CBUUID(string: "00001019-0000-1000-8000-00805f9b34fb")
    let fanPowerUUID    = CBUUID(string: "0000101a-0000-1000-8000-00805f9b34fb")
    let fanRpmAltUUID   = CBUUID(string: "0000101c-0000-1000-8000-00805f9b34fb")
    let fanPowerAltUUID = CBUUID(string: "0000101d-0000-1000-8000-00805f9b34fb")

    /// Official Touwan (`Jacket3Processor`, `Jacket6ProProcessor`, `Jacket8ProProcessor`)
    /// subscribes ONLY to `0x1015` (STATUS) for runtime telemetry/events — never `0x1016` (LOGGER debug text).
    var notifyingUUIDs: Set<CBUUID> {
        [statusUUID, CBUUID(string: "1015")]
    }

    var writableUUIDs: Set<CBUUID> {
        [
            coolingModeUUID, fanSpeedUUID, lightModeUUID, overclockUUID, autoTempUUID,
            CBUUID(string: "1011"), CBUUID(string: "1012"), CBUUID(string: "1013"),
            CBUUID(string: "1017"), CBUUID(string: "1018")
        ]
    }

    /// Official 9-gear table shared by `Jacket6ProManagerV2`, `Jacket6ProPlusManagerV2`, and `Jacket8ProManagerV2`.
    static let modernGearBytes: [UInt8] = [40, 46, 52, 58, 64, 68, 72, 76, 80]

    private var modeChar: CBCharacteristic?
    private var fanChar: CBCharacteristic?
    private var lightChar: CBCharacteristic?
    private var tempChar: CBCharacteristic?
    private var statusChar: CBCharacteristic?
    private var overclockChar: CBCharacteristic?
    private var autoTempChar: CBCharacteristic?
    private var fanRpmChar: CBCharacteristic?
    private var fanPowerChar: CBCharacteristic?

    private var pendingFanWorkItem: DispatchWorkItem?
    private var pendingOverclockWorkItem: DispatchWorkItem?
    private var pendingLightWorkItem: DispatchWorkItem?
    private var telemetryPollTimer: Timer?
    private weak var peripheral: CBPeripheral?

    /// Minimum spacing between flash-backed `0x1013` writes across REDMAGIC coolers.
    /// Rapid writes (e.g. hue slider dragging or software PWM streaming) lock up the 8 KB PhyPlus
    /// NOR flash / LED MCU until USB-C power-cycle.
    static let fiveProMinLightWriteInterval: TimeInterval = 0.65
    static let fiveProThermalMinInterval: TimeInterval = 2.5
    static let fiveProThermalMinColorDelta: Int = 32

    private var lastWrittenLightPayload: [UInt8]?
    private var lastLightWriteAt: TimeInterval = 0

    private var lastWrittenRawMode: UInt8?
    private var lastWrittenMode: CoolingMode?
    private var lastWrittenFan: UInt8?
    private var lastWrittenOverclock: Bool?
    private var lastReadFan: UInt8?
    private var lastReportedAttached: Bool?

    // Cached live telemetry fields assembled from 0x1011 / 0x1014 / 0x1015 tags / 0x1019-101D
    private var cachedColdC: Int?
    private var cachedFanRPM: Int?
    private var cachedWatts: Int?
    /// Hardware-confirmed TEC state from 0x1011 readback (0x02 = ON, 0x03 = OFF).
    private var cachedTecActive: Bool?
    private var lastLoggedTempC: Int?
    private var lastLoggedTempAt: TimeInterval = 0

    /// Slow, read-only temperature refresh for 4 Pro / 5 Pro (no continuous stream).
    /// Only reads 0x1014 (never 0x1015/0x1016, never writes) to stay clear of the
    /// flash-backed LED path that destabilised the 5 Pro under 2s 0x1015 polling.
    static let slowTemperaturePollInterval: TimeInterval = 10.0

    private var is5Pro: Bool {
        profile.id.contains("5pro") || profile.modelName.contains("5 Pro")
    }

    private var is8Pro: Bool {
        Self.is8ProProfile(profile)
    }

    private var usesNineGearTable: Bool {
        Self.usesNineGearTable(profile: profile)
    }

    private var supportsOverclock: Bool {
        Self.supportsOverclock(profile: profile)
    }

    private var supportsInternalAutoTemp: Bool {
        Self.supportsInternalAutoTemp(profile: profile)
    }

    static func is8ProProfile(_ profile: DeviceProfile) -> Bool {
        profile.id.contains("8pro") || profile.modelName.contains("8 Pro")
    }

    static func usesNineGearTable(profile: DeviceProfile) -> Bool {
        profile.brand == "REDMAGIC" && (profile.id.contains("6pro") || profile.id.contains("8pro"))
    }

    /// Official Touwan uses `0x1017` (`0x01`/`0x00`) for Overclock/Diablo on 6 Pro / 6 Pro+ / 8 Pro.
    /// On 5 Pro, `0x1017` is `CHARGER_LESSWIRE` — never write Overclock there!
    static func supportsOverclock(profile: DeviceProfile) -> Bool {
        profile.brand == "REDMAGIC" && (profile.id.contains("6pro") || profile.id.contains("8pro"))
    }

    /// Official Touwan supports autonomous internal PID (`0x1018` ITC) on 6 Pro / 6 Pro+ / 8 Pro.
    /// Disabling it (`0x00`) on connect prevents the cooler's internal PID from fighting macOS control.
    static func supportsInternalAutoTemp(profile: DeviceProfile) -> Bool {
        profile.brand == "REDMAGIC" && (profile.id.contains("6pro") || profile.id.contains("8pro"))
    }

    /// Whether `0x1014` / `0x1015` tag `0x04` carries a live temperature worth showing.
    /// Verified live on the REDMAGIC 5 Pro (PA3136, FW V119): it stays at 32°C (0x20) both while the
    /// TEC is cooling and after 0x1011 = 0x03 with the fan stopped and the plate warmer than ambient.
    /// In Touwan it only feeds the "Automático" light bands, never a numeric readout.
    static func reportsLiveTemperature(profile: DeviceProfile) -> Bool {
        !(profile.id.contains("5pro") || profile.modelName.contains("5 Pro"))
    }

    init(profile: DeviceProfile) {
        self.profile = profile
    }

    func didConnect(peripheral: CBPeripheral) {
        self.peripheral = peripheral
    }

    func didDiscoverCharacteristics(characteristics: [CBUUID: CBCharacteristic], peripheral: CBPeripheral) {
        self.peripheral = peripheral
        let propsSummary = characteristics
            .map { "\($0.key.uuidString.lowercased()):0x\(String(format: "%02X", $0.value.properties.rawValue))" }
            .sorted()
            .joined(separator: ", ")
        EventLogger.record("REDMAGIC — discovered chars [\(propsSummary)]")

        for (uuid, char) in characteristics {
            let str = uuid.uuidString.lowercased()
            if str.contains("1011") { modeChar = char }
            if str.contains("1012") { fanChar = char }
            if str.contains("1013") { lightChar = char }
            if str.contains("1014") { tempChar = char }
            if str.contains("1015") { statusChar = char }
            if str.contains("1017") { overclockChar = char }
            if str.contains("1018") { autoTempChar = char }
            if str.contains("1019") || (str.contains("101c") && fanRpmChar == nil) { fanRpmChar = char }
            if str.contains("101a") || (str.contains("101d") && fanPowerChar == nil) { fanPowerChar = char }
        }

        // Disable autonomous internal PID (0x1018 ITC) on 6 Pro / 6 Pro+ / 8 Pro so
        // macOS Autopilot/Manual/Turbo has exclusive control without fighting firmware PID.
        if supportsInternalAutoTemp, let autoTempChar,
           autoTempChar.properties.contains(.write) || autoTempChar.properties.contains(.writeWithoutResponse) {
            let wType: CBCharacteristicWriteType = autoTempChar.properties.contains(.write) ? .withResponse : .withoutResponse
            EventLogger.record("REDMAGIC — disabling internal ITC (0x1018 -> 0x00) for exclusive macOS control")
            peripheral.writeValue(Data([0x00]), for: autoTempChar, type: wType)
        }

        // Seed initial hardware status once (mode & fan are authoritatively pushed by AppDelegate.onConnected()).
        // Official Touwan `Jacket3ManagerV2.onConnected` queries Hall (0x1011 TEC state) and
        // Temperature (0x1014) on EVERY REDMAGIC model, including 4 Pro / 5 Pro.
        if let statusChar, statusChar.properties.contains(.read) {
            peripheral.readValue(for: statusChar)
        }
        if let lightChar, lightChar.properties.contains(.read) {
            peripheral.readValue(for: lightChar)
        }
        if let modeChar, modeChar.properties.contains(.read) {
            peripheral.readValue(for: modeChar)
        }
        // 0x1014 is only trusted where it really moves. On the 5 Pro (FW V119) it was verified
        // frozen at 32°C (raw 0x20) with the TEC cooling AND with the TEC off and the plate warm,
        // so it is neither read nor polled there.
        if Self.reportsLiveTemperature(profile: profile) {
            if let tempChar, tempChar.properties.contains(.read) {
                peripheral.readValue(for: tempChar)
            }
            if !profile.hasTelemetryStream, tempChar != nil {
                startSlowTemperaturePolling()
            }
        }
        if profile.hasTelemetryStream {
            if is8Pro {
                if let fanRpmChar, fanRpmChar.properties.contains(.read) {
                    peripheral.readValue(for: fanRpmChar)
                }
                if let fanPowerChar, fanPowerChar.properties.contains(.read) {
                    peripheral.readValue(for: fanPowerChar)
                }
            }
            startPolling()
        }
    }

    private func startSlowTemperaturePolling() {
        telemetryPollTimer?.invalidate()
        let timer = Timer(timeInterval: Self.slowTemperaturePollInterval, repeats: true) { [weak self] _ in
            guard let self, let peripheral = self.peripheral,
                  let tempChar = self.tempChar, tempChar.properties.contains(.read) else { return }
            peripheral.readValue(for: tempChar)
        }
        RunLoop.main.add(timer, forMode: .common)
        telemetryPollTimer = timer
    }

    private func startPolling() {
        telemetryPollTimer?.invalidate()
        // Gentle 3s fallback poll of real telemetry chars (0x1014, and 0x1019/0x101A on 8 Pro)
        // for models with telemetry streams. Never touches 0x1016 (LOGGER) or 5 Pro/4 Pro.
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self, let peripheral = self.peripheral, self.profile.hasTelemetryStream else { return }
            if let tempChar = self.tempChar, tempChar.properties.contains(.read) {
                peripheral.readValue(for: tempChar)
            }
            if self.is8Pro {
                if let fanRpmChar = self.fanRpmChar, fanRpmChar.properties.contains(.read) {
                    peripheral.readValue(for: fanRpmChar)
                }
                if let fanPowerChar = self.fanPowerChar, fanPowerChar.properties.contains(.read) {
                    peripheral.readValue(for: fanPowerChar)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        telemetryPollTimer = timer
    }

    /// Maps logical fan percentage (`0` or `40..100%`) to the hardware byte written on `0x1012`.
    /// Verified across the entire REDMAGIC lineup in official CN Touwan (`V3.4.0.202610301050`):
    ///  - 4 Pro & 5 Pro (`Jacket4ActivityV3`, `Jacket5ActivityV3`): continuous `40..80` (`0x28..0x50`).
    ///  - 6 Pro, 6 Pro+ & 8 Pro (`Jacket6ProManagerV2`, `Jacket6ProPlusManagerV2`, `Jacket8ProManagerV2`):
    ///    9-gear discrete table `[40, 46, 52, 58, 64, 68, 72, 76, 80]` (max `80`, never `100`).
    static func encodeFanByte(percent: UInt8, profile: DeviceProfile) -> UInt8 {
        let clamped = min(percent, 100)
        if clamped == 0 { return 0 }
        if clamped <= 40 { return 40 }
        if usesNineGearTable(profile: profile) {
            let idx = min(max(((Int(clamped) - 40) * (modernGearBytes.count - 1) + 30) / 60, 0),
                          modernGearBytes.count - 1)
            return modernGearBytes[idx]
        }
        let raw = 40 + ((Int(clamped) - 40) * 40 + 30) / 60
        return UInt8(min(max(raw, 40), 80))
    }

    /// Backwards-compatible helper mapping `0` or `40..100%` to `40..80` (`0x28..0x50`).
    static func encodeFanByte(percent: UInt8, is5Pro: Bool) -> UInt8 {
        let clamped = min(percent, 100)
        if clamped == 0 { return 0 }
        if clamped <= 40 { return 40 }
        let raw = 40 + ((Int(clamped) - 40) * 40 + 30) / 60
        return UInt8(min(max(raw, 40), 80))
    }

    /// Maps hardware `0x1012` readback (`40..80`) back to logical UI fan percentage (`0` or `40..100%`).
    static func decodeFanPercent(raw: UInt8, is5Pro: Bool = true) -> UInt8 {
        if raw == 0 { return 0 }
        if raw <= 40 { return 40 }
        if raw >= 80 { return 100 }
        let pct = 40 + ((Int(raw) - 40) * 60 + 20) / 40
        return UInt8(min(max(pct, 40), 100))
    }

    /// Decodes `0x1014` or `0x1015` tag `0x04` cold-plate temperature byte (signed `Int8`).
    /// On REDMAGIC 8 Pro (`C5448b.java:613,644`), official Touwan applies a `-6°C` display offset.
    static func decodeTemperatureC(rawByte: UInt8, profile: DeviceProfile) -> Int {
        let signed = Int(Int8(bitPattern: rawByte))
        return is8ProProfile(profile) ? (signed - 6) : signed
    }

    /// Decodes REDMAGIC 8 Pro Big-Endian 2-byte RPM (`C5448b.java:798`: `(b[0] << 8) | b[1]`).
    static func decode8ProFanRPM(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 2 else { return nil }
        return (Int(bytes[0]) << 8) | Int(bytes[1])
    }

    /// Decodes REDMAGIC 8 Pro 1-byte live power in Watts (`C5448b.java:700`: valid `0...50`).
    static func decode8ProWatts(_ rawByte: UInt8) -> Int? {
        let watts = Int(rawByte)
        return (0...50).contains(watts) ? watts : nil
    }

    func apply(mode: CoolingMode, fanPercent: UInt8, peripheral: CBPeripheral) {
        let targetSpeed = mode.isOn ? min(fanPercent, 100) : 0
        let rawFanByte = Self.encodeFanByte(percent: targetSpeed, profile: profile)

        // Official CN Touwan (`Jacket3ManagerV2`, `Jacket6ProActivityV3`, `Jacket8ProViewModel`):
        // ALL modern REDMAGIC coolers (4 Pro / 5 Pro / 6 Pro / 6 Pro+ / 8 Pro) use binary
        // power switch on 0x1011: 0x02 = ON, 0x03 = OFF. Never write 0x01 or 0x08!
        let rawByte: UInt8 = mode.isOn ? 0x02 : 0x03
        let targetOverclock: Bool? = supportsOverclock ? (mode == .max && targetSpeed >= 95) : nil

        let modeByteChanged = (rawByte != lastWrittenRawMode)
        let fanChanged = (targetSpeed != lastWrittenFan)
        let overclockChanged = (targetOverclock != nil && targetOverclock != lastWrittenOverclock)

        // Skip redundant writes if the hardware is already confirmed at this exact mode, fan, and overclock.
        guard modeByteChanged || fanChanged || overclockChanged else { return }

        pendingFanWorkItem?.cancel()
        pendingOverclockWorkItem?.cancel()

        if modeByteChanged {
            // Mode transitions on 0x1011 reset the cooler's LED MCU; allow the next
            // scheduled LED reassertion to re-write the active color once.
            lastWrittenLightPayload = nil
            if let modeChar {
                lastWrittenRawMode = rawByte
                lastWrittenMode = mode
                EventLogger.record("REDMAGIC — writing mode 0x\(String(format: "%02X", rawByte)) to 1011")
                peripheral.writeValue(Data([rawByte]), for: modeChar, type: .withResponse)
                // Confirm the TEC state straight from hardware (read-only 0x1011 readback).
                if modeChar.properties.contains(.read) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self, weak peripheral] in
                        guard let self, let peripheral, let modeChar = self.modeChar else { return }
                        peripheral.readValue(for: modeChar)
                    }
                }
            } else {
                EventLogger.record("REDMAGIC — apply error: modeChar is nil")
            }
        } else {
            lastWrittenMode = mode
        }

        // Deferred fan speed write (cooler firmware requires ~200ms spacing after mode change)
        let fanDelay = modeByteChanged ? Config.BLE.fanWriteDelay : 0.0
        if modeByteChanged || fanChanged {
            let work = DispatchWorkItem { [weak self, weak peripheral] in
                guard let self, let peripheral, let fanChar = self.fanChar else {
                    EventLogger.record("REDMAGIC — apply error: fanChar is nil")
                    return
                }
                self.lastWrittenFan = targetSpeed
                EventLogger.record("REDMAGIC — writing fan \(targetSpeed)% (raw \(rawFanByte)) to 1012")
                peripheral.writeValue(Data([rawFanByte]), for: fanChar, type: .withResponse)
            }
            pendingFanWorkItem = work
            if fanDelay > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + fanDelay, execute: work)
            } else {
                work.perform()
            }
        }

        // Overclock / Diablo toggle on 0x1017 (6 Pro / 6 Pro+ / 8 Pro only; never 5 Pro)
        if overclockChanged, let desiredOverclock = targetOverclock, let overclockChar {
            let ocDelay = fanDelay + ((modeByteChanged || fanChanged) ? 0.16 : 0.0)
            let ocWork = DispatchWorkItem { [weak self, weak peripheral] in
                guard let self, let peripheral else { return }
                self.lastWrittenOverclock = desiredOverclock
                let byte: UInt8 = desiredOverclock ? 0x01 : 0x00
                EventLogger.record("REDMAGIC — writing overclock \(desiredOverclock ? "ON" : "OFF") (0x\(String(format: "%02X", byte))) to 1017")
                let wType: CBCharacteristicWriteType = overclockChar.properties.contains(.write) ? .withResponse : .withoutResponse
                peripheral.writeValue(Data([byte]), for: overclockChar, type: wType)
            }
            pendingOverclockWorkItem = ocWork
            if ocDelay > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + ocDelay, execute: ocWork)
            } else {
                ocWork.perform()
            }
        }
    }

    /// Official CN Touwan (`C7288e0.java`) leaves `ColorSeekBar.onProgressChanged` empty and
    /// commits `0x1013` once on touch release (`onStopTrackingTouch`) across ALL REDMAGIC models
    /// (4 Pro / 5 Pro / 6 Pro / 6 Pro+ / 8 Pro) so dragging never hammers NOR flash / LED MCU.
    static func shouldDeferHueWriteUntilMouseUp(profile: DeviceProfile) -> Bool {
        profile.brand == "REDMAGIC"
    }

    static func encodeLightPayload(effect: UInt8, color: RGB, is5Pro: Bool = true) -> [UInt8] {
        // Verified directly from official CN Touwan APK (V3.4.0.202610301050, C7291f0.java — shared
        // across Jacket4, Jacket5, Jacket6, Jacket6Pro, Jacket6ProPlus, and Jacket8Pro) and
        // live hardware validation on REDMAGIC 5 Pro (PA3136, FW FV1B.3.6.8 / V119):
        //   0x01 00 00 00 = Touwan "Automático" (light_auto): MCU-driven colours from its own 0x1014
        //                   temperature (bands < 18 / 18–24 / >= 25 °C); shown as Rainbow and Auto in our UI
        //   0x02 00 00 00 = Colorful Breath (light_breathe full)
        //   0x03 R  G  B  = Monochrome Breath (light_breathe single)
        //   0x04 R  G  B  = Solid / Always On (light_all_on)
        //   0x06 00 00 00 = LED Off (0x00 is rejected across modern REDMAGIC firmwares)
        switch effect {
        case LedEffect.DeviceEffect.off.rawValue:
            return [0x06, 0x00, 0x00, 0x00]
        case LedEffect.DeviceEffect.rainbow.rawValue:
            return [0x01, 0x00, 0x00, 0x00]
        case LedEffect.DeviceEffect.colorfulBreath.rawValue:
            return [0x02, 0x00, 0x00, 0x00]
        case LedEffect.DeviceEffect.monochromeBreath.rawValue:
            return [0x03, color.r, color.g, color.b]
        case LedEffect.DeviceEffect.steady.rawValue:
            return [0x04, color.r, color.g, color.b]
        default:
            return [0x04, color.r, color.g, color.b]
        }
    }

    /// Filters out sub-degree thermal jitter across REDMAGIC coolers so flash-backed `0x1013`
    /// is never hammered at 1 Hz during steady load, while still tracking real color zones
    /// (Blue -> Cyan -> Green -> Yellow -> Orange -> Red) and snapping immediately to endpoints.
    static func shouldSkipFiveProThermalUpdate(previous: RGB?, next: RGB, elapsed: TimeInterval) -> Bool {
        guard let previous else { return false }
        if previous == next { return true }
        let isEndpoint = (next == RGB(r: 0, g: 100, b: 255)) || (next == RGB(r: 255, g: 0, b: 0))
        if isEndpoint && elapsed >= fiveProMinLightWriteInterval {
            return false
        }
        if elapsed < fiveProThermalMinInterval {
            return true
        }
        let maxDelta = max(
            abs(Int(next.r) - Int(previous.r)),
            max(abs(Int(next.g) - Int(previous.g)), abs(Int(next.b) - Int(previous.b)))
        )
        return maxDelta < fiveProThermalMinColorDelta
    }

    private func commitLightWrite(_ payload: [UInt8],
                                  effect: UInt8,
                                  color: RGB,
                                  lightChar: CBCharacteristic,
                                  peripheral: CBPeripheral) {
        if payload == lastWrittenLightPayload {
            return
        }
        lastWrittenLightPayload = payload
        lastLightWriteAt = Date().timeIntervalSince1970
        let hexStr = payload.map { String(format: "%02X", $0) }.joined(separator: " ")
        EventLogger.record("REDMAGIC — setLight effect \(effect), RGB(\(color.r),\(color.g),\(color.b)) -> bytes: [\(hexStr)]")
        let writeType: CBCharacteristicWriteType = lightChar.properties.contains(.write) ? .withResponse : .withoutResponse
        peripheral.writeValue(Data(payload), for: lightChar, type: writeType)
    }

    func setLight(effect: UInt8, color: RGB, peripheral: CBPeripheral) {
        guard let lightChar else { return }

        let payload = Self.encodeLightPayload(effect: effect, color: color, is5Pro: is5Pro)

        // Skip redundant identical writes (e.g. 30s heartbeat or fan-only adjustments)
        // and coalesce rapid bursts across all REDMAGIC models to protect flash-backed 0x1013.
        if pendingLightWorkItem == nil && payload == lastWrittenLightPayload {
            return
        }

        pendingLightWorkItem?.cancel()
        pendingLightWorkItem = nil

        let now = Date().timeIntervalSince1970
        let elapsed = now - lastLightWriteAt
        if elapsed >= Self.fiveProMinLightWriteInterval {
            commitLightWrite(payload, effect: effect, color: color, lightChar: lightChar, peripheral: peripheral)
        } else {
            let wait = Self.fiveProMinLightWriteInterval - elapsed
            let work = DispatchWorkItem { [weak self, weak peripheral, weak lightChar] in
                guard let self, let peripheral, let lightChar else { return }
                self.pendingLightWorkItem = nil
                self.commitLightWrite(payload, effect: effect, color: color, lightChar: lightChar, peripheral: peripheral)
            }
            pendingLightWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: work)
        }
    }

    private func makeTelemetrySnapshot() -> CoolerTelemetry? {
        guard cachedColdC != nil || cachedFanRPM != nil || cachedWatts != nil || cachedTecActive != nil else { return nil }
        return CoolerTelemetry(
            coldC: cachedColdC ?? 0,
            hotC: 0,
            ambientC: 0,
            fanRPM: cachedFanRPM,
            watts: cachedWatts,
            tecActive: cachedTecActive,
            hasPlateTemperature: cachedColdC != nil
        )
    }

    /// Decodes a 0x1011 readback into the hardware TEC state (`0x02` = ON, `0x03` = OFF).
    static func decodeTecActive(rawMode: UInt8) -> Bool? {
        switch rawMode {
        case 0x02: return true
        case 0x03: return false
        default:   return nil
        }
    }

    private func recordTemperature(_ tempC: Int, source: String, raw: UInt8) {
        cachedColdC = tempC
        let now = Date().timeIntervalSince1970
        // Log on every change, plus a once-a-minute heartbeat so steady readings remain provable.
        if lastLoggedTempC != tempC || now - lastLoggedTempAt >= 60.0 {
            lastLoggedTempC = tempC
            lastLoggedTempAt = now
            EventLogger.record("REDMAGIC — temp \(source): \(tempC)°C (raw 0x\(String(format: "%02X", raw)))")
        }
    }

    func handleCharacteristicUpdate(characteristic: CBCharacteristic, peripheral: CBPeripheral) -> DriverUpdate {
        guard let data = characteristic.value, !data.isEmpty else { return .none }

        let uuidStr = characteristic.uuid.uuidString.lowercased()
        let bytes = [UInt8](data)

        // 1. Cooling Mode readback (0x1011)
        if uuidStr.contains("1011") {
            let raw = bytes[0]
            EventLogger.record("REDMAGIC — mode readback on 1011: 0x\(String(format: "%02X", raw))")
            let liveTemperature = Self.reportsLiveTemperature(profile: profile)
            if let tec = Self.decodeTecActive(rawMode: raw) {
                cachedTecActive = tec
                // Models with a live 0x1014 piggy-back the TEC state on a fresh temperature read.
                if liveTemperature, let tempChar, tempChar.properties.contains(.read) {
                    peripheral.readValue(for: tempChar)
                }
            }
            let resolvedMode: CoolingMode
            if raw == 0x03 {
                resolvedMode = .off
            } else if let lastWrittenMode, lastWrittenMode.isOn {
                // Binary ON (0x02) — preserve logical tier commanded rather than clobbering .low/.max.
                resolvedMode = lastWrittenMode
            } else {
                let fan = lastReadFan ?? lastWrittenFan ?? 60
                resolvedMode = (fan >= 85) ? .max : (fan >= 65 ? .medium : .low)
            }
            // 5 Pro: no trustworthy temperature, so deliver the hardware TEC state directly.
            if !liveTemperature, cachedTecActive != nil, let snap = makeTelemetrySnapshot() {
                return .modeWithTelemetry(resolvedMode, snap)
            }
            return .mode(resolvedMode)
        }

        // 2. Fan speed readback (0x1012)
        if uuidStr.contains("1012") {
            let raw = bytes[0]
            let decoded: UInt8
            if let lastWrittenFan, Self.encodeFanByte(percent: lastWrittenFan, profile: profile) == raw {
                decoded = lastWrittenFan
            } else {
                decoded = Self.decodeFanPercent(raw: raw, is5Pro: is5Pro)
            }
            lastReadFan = decoded
            EventLogger.record("REDMAGIC — fan readback on 1012: \(decoded)% (raw \(raw))")
            return .fan(decoded)
        }

        // 3. Cold-plate temperature readback (0x1014)
        if uuidStr.contains("1014") {
            guard Self.reportsLiveTemperature(profile: profile) else { return .none }
            let tempC = Self.decodeTemperatureC(rawByte: bytes[0], profile: profile)
            recordTemperature(tempC, source: "readback on 1014", raw: bytes[0])
            if let snap = makeTelemetrySnapshot() {
                return .telemetry(snap)
            }
            return .none
        }

        // 4. Tagged status / telemetry stream (0x1015 — C5312d / C5379b / C5448b)
        if uuidStr.contains("1015") {
            let tag = bytes[0]
            switch tag {
            case 0x02 where bytes.count >= 2:
                let decoded = Self.decodeFanPercent(raw: bytes[1], is5Pro: is5Pro)
                lastReadFan = decoded
                return .fan(decoded)

            case 0x04 where bytes.count >= 2:
                // Official tagged temperature notification (C5312d tag 4 -> onTemperature). Ignored on
                // the 5 Pro, where the value is frozen. A bare 1-byte `0x04` remains the 5 Pro
                // magnet-cutoff event handled below.
                guard Self.reportsLiveTemperature(profile: profile) else { return .none }
                let tempC = Self.decodeTemperatureC(rawByte: bytes[1], profile: profile)
                recordTemperature(tempC, source: "status tag 0x04 on 1015", raw: bytes[1])
                if let snap = makeTelemetrySnapshot() {
                    return .telemetry(snap)
                }
                return .none

            case 0x08 where bytes.count >= 3 && is8Pro:
                // Official 8 Pro Big-Endian RPM notification
                if let rpm = Self.decode8ProFanRPM(Array(bytes[1..<3])) {
                    cachedFanRPM = rpm
                    if let snap = makeTelemetrySnapshot() {
                        return .telemetry(snap)
                    }
                }
                return .none

            case 0x09 where bytes.count >= 2 && is8Pro:
                // Official 8 Pro live power notification (0..50 W)
                if let watts = Self.decode8ProWatts(bytes[1]) {
                    cachedWatts = watts
                    if let snap = makeTelemetrySnapshot() {
                        return .telemetry(snap)
                    }
                }
                return .none

            case 0x05, 0x04:
                // On 5 Pro: 0x05 indicates normal active operation; 1-byte 0x04 indicates magnet cutoff.
                // On 6 Pro / 6 Pro+ / 8 Pro: tag 0x05 is `onOutputHasLoad` (value byte 0x80/0x81 = load present, 0x00/0x01 = no load).
                let attached: Bool
                if is5Pro {
                    attached = (tag == 0x05)
                } else if tag == 0x05 && bytes.count >= 2 {
                    // Jacket6ProManagerV2.onOutputHasLoad: 0x80/0x81 (-128/-127) = true, 0x00/0x01 = false
                    attached = (bytes[1] & 0x80) != 0
                } else {
                    return .none
                }
                if lastReportedAttached != attached {
                    lastReportedAttached = attached
                    let hex = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
                    EventLogger.record("REDMAGIC — hall/load status changed: attached=\(attached) (raw: \(hex))")
                }
                return .mountAttached(attached)

            default:
                return .none
            }
        }

        // 5. 8 Pro direct Fan RPM characteristic (0x1019 / 0x101C)
        if (uuidStr.contains("1019") || uuidStr.contains("101c")), is8Pro,
           let rpm = Self.decode8ProFanRPM(bytes) {
            cachedFanRPM = rpm
            if let snap = makeTelemetrySnapshot() {
                return .telemetry(snap)
            }
            return .none
        }

        // 6. 8 Pro direct Power Watts characteristic (0x101A / 0x101D)
        if (uuidStr.contains("101a") || uuidStr.contains("101d")), is8Pro,
           let watts = Self.decode8ProWatts(bytes[0]) {
            cachedWatts = watts
            if let snap = makeTelemetrySnapshot() {
                return .telemetry(snap)
            }
            return .none
        }

        // 7. Light effect readback (0x1013)
        if uuidStr.contains("1013") {
            let hexStr = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
            EventLogger.record("REDMAGIC — light readback on 1013 [\(bytes.count)B]: \(hexStr)")
        }

        return .none
    }

    func disconnect() {
        telemetryPollTimer?.invalidate()
        telemetryPollTimer = nil
        pendingFanWorkItem?.cancel()
        pendingFanWorkItem = nil
        pendingOverclockWorkItem?.cancel()
        pendingOverclockWorkItem = nil
        pendingLightWorkItem?.cancel()
        pendingLightWorkItem = nil
        lastWrittenLightPayload = nil
        lastLightWriteAt = 0
        lastWrittenRawMode = nil
        lastWrittenMode = nil
        lastWrittenFan = nil
        lastWrittenOverclock = nil
        lastReadFan = nil
        lastReportedAttached = nil
        cachedColdC = nil
        cachedFanRPM = nil
        cachedWatts = nil
        cachedTecActive = nil
        lastLoggedTempC = nil
        lastLoggedTempAt = 0
        modeChar = nil
        fanChar = nil
        lightChar = nil
        tempChar = nil
        statusChar = nil
        overclockChar = nil
        autoTempChar = nil
        fanRpmChar = nil
        fanPowerChar = nil
        peripheral = nil
    }
}
