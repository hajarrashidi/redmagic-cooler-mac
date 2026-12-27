import Foundation
import CoreBluetooth

/// Dedicated driver for the Black Shark cooler family:
///  - Black Shark MagCooler 4 Pro (27W TEC)
///  - Black Shark MagCooler 5 Pro (35W TEC, BR42/BR52)
///  - Black Shark MagCooler 6 Max (40W TEC, BR64)
///
/// Implements the reverse-engineered protocol from BlackSharkLib / Moblin / Shark Arsenal (`cooler_br64`):
/// Service: `0000A0A0-3C17-D293-8E48-14FE2E4DA212`
/// Write:   `0000A001-0000-1000-8000-00805F9B34FB` (.withoutResponse)
/// Read:    `0000A002-0000-1000-8000-00805F9B34FB`
final class BlackSharkDriver: CoolerDriver {

    let profile: DeviceProfile

    enum BR64WorkMode: UInt8, Equatable {
        case overclock = 0x01
        case ai = 0x02
        case silent = 0x03
        case custom = 0x04
    }

    let serviceUUID = CBUUID(string: "0000A0A0-3C17-D293-8E48-14FE2E4DA212")

    let writeCharacteristicUUID = CBUUID(string: "0000A001-3C17-D293-8E48-14FE2E4DA212")
    let readCharacteristicUUID  = CBUUID(string: "0000A002-3C17-D293-8E48-14FE2E4DA212")

    private static let sigWriteCharacteristicUUID = CBUUID(string: "0000A001-0000-1000-8000-00805F9B34FB")
    private static let sigReadCharacteristicUUID  = CBUUID(string: "0000A002-0000-1000-8000-00805F9B34FB")

    var notifyingUUIDs: Set<CBUUID> {
        [readCharacteristicUUID, Self.sigReadCharacteristicUUID, CBUUID(string: "A002")]
    }
    var writableUUIDs: Set<CBUUID> {
        [writeCharacteristicUUID, Self.sigWriteCharacteristicUUID, CBUUID(string: "A001")]
    }

    private var writeChar: CBCharacteristic?
    private var readChar: CBCharacteristic?
    private var pendingWorkItem: DispatchWorkItem?
    private var pendingLightWorkItem: DispatchWorkItem?
    private var initQueryWorkItems: [DispatchWorkItem] = []
    private enum BR64SmoothAnimation: Equatable {
        case rainbow
        case pulseRainbow
        case pulseMonochrome(RGB)
    }

    private var telemetryPollTimer: Timer?
    private var smoothLightTimer: Timer?
    private var activeSmoothAnimation: BR64SmoothAnimation?
    private var smoothRainbowHue: Double = 0.0
    private var smoothPulsePhase: Double = 0.0
    private weak var peripheral: CBPeripheral?
    private var lastAppliedCommands: [[UInt8]]?
    private var lastLightingModeByte: UInt8?
    private var lastAppliedLightFrame: [UInt8]?
    private var lastLoggedTelemetryKey: String?
    private var lastLoggedTelemetryTime: TimeInterval = 0
    private(set) var latestInputVoltsTier: Int?
    private(set) var reportedWorkMode: BR64WorkMode?
    private(set) var reportedWorkGear: UInt8?
    private(set) var reportedLowTecEnabled: Bool?
    /// Hardware-confirmed desk/table mode from `85 07 08 00 <00|01>` (`01` = TEC paused, fan only).
    private(set) var reportedTableMode: Bool?
    private(set) var preferNativeOverclock: Bool = false

    var supportsLowTec: Bool { is6Max }
    var supportsNativeOverclock: Bool { is6Max }
    var isAnimatingLight: Bool { smoothLightTimer != nil }

    func setPreferNativeOverclock(_ enabled: Bool) {
        guard is6Max else { return }
        preferNativeOverclock = enabled
    }

    private var is5Pro: Bool {
        profile.id.contains("5pro") || profile.modelName.contains("5 Pro")
    }

    private var is6Max: Bool {
        profile.id.contains("6max") || profile.modelName.contains("6 Max")
    }

    /// 5 Pro (`BR42`/`BR52`) and 6 Max (`BR64`) share the A0A0 v2 command framing.
    private var usesV2Protocol: Bool {
        is5Pro || is6Max
    }

    init(profile: DeviceProfile) {
        self.profile = profile
    }

    deinit {
        telemetryPollTimer?.invalidate()
        smoothLightTimer?.invalidate()
    }

    func didConnect(peripheral: CBPeripheral) {
        self.peripheral = peripheral
    }

    private var preferredWriteType: CBCharacteristicWriteType {
        guard let writeChar else { return .withoutResponse }
        return writeChar.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
    }

    func didDiscoverCharacteristics(characteristics: [CBUUID: CBCharacteristic], peripheral: CBPeripheral) {
        self.peripheral = peripheral
        let propsSummary = characteristics
            .map { "\($0.key.uuidString.lowercased()):0x\(String(format: "%02X", $0.value.properties.rawValue))" }
            .sorted()
            .joined(separator: ", ")
        EventLogger.record("BLACKSHARK — discovered chars [\(propsSummary)] for \(profile.modelName)")
        for (uuid, char) in characteristics {
            let str = uuid.uuidString.lowercased()
            if uuid == writeCharacteristicUUID || uuid == Self.sigWriteCharacteristicUUID || str.contains("a001") {
                writeChar = char
            }
            if uuid == readCharacteristicUUID || uuid == Self.sigReadCharacteristicUUID || str.contains("a002") {
                readChar = char
            }
        }

        // Start active telemetry polling timer (every 2.0s)
        startTelemetryPolling()

        if is6Max {
            sendBR64InitialQueries(peripheral: peripheral)
        }
    }

    private func startTelemetryPolling() {
        telemetryPollTimer?.invalidate()
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.pollTelemetry()
        }
        RunLoop.main.add(timer, forMode: .common)
        telemetryPollTimer = timer
        // Immediate first poll
        pollTelemetry()
    }

    func br64InitialQueryCommands() -> [[UInt8]] {
        [
            [0x05, 0x07, 0x08, 0x00, 0x00], // getTableWorkModeCmd
            [0x05, 0x05, 0x08, 0x00, 0x00], // getWorkModeCmd
            [0x05, 0x01, 0x20, 0x00, 0x00], // getLightingParametersCmd
            [0x05, 0x04, 0x30, 0x00, 0x00], // getFirmwareVersionCmd
        ]
    }

    private func sendBR64InitialQueries(peripheral: CBPeripheral) {
        initQueryWorkItems.forEach { $0.cancel() }
        initQueryWorkItems.removeAll()

        let queries = [[0x05, 0x06, 0x20, 0x00, 0x00]] + br64InitialQueryCommands() + [
            [0x05, 0x06, 0x08, 0x00, 0x00], // getLowTecStatusCmd
            [0x05, 0x06, 0x18, 0x00, 0x00], // getLowTecTemperatureCmd
        ]
        for (idx, cmd) in queries.enumerated() {
            let work = DispatchWorkItem { [weak self, weak peripheral] in
                guard let self, let peripheral, let writeChar = self.writeChar else { return }
                peripheral.writeValue(Data(cmd), for: writeChar, type: self.preferredWriteType)
            }
            initQueryWorkItems.append(work)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.30 + Double(idx) * 0.08, execute: work)
        }
    }

    func telemetryPollCommand() -> [UInt8] {
        // MagCooler 5 Pro (BR42/BR52) & 6 Max (BR64): [0x05, 0x06, 0x20, 0x00, 0x00]
        // MagCooler 4 Pro: [0x05, 0x06, 0x00, 0x00, 0x00]
        usesV2Protocol ? [0x05, 0x06, 0x20, 0x00, 0x00] : [0x05, 0x06, 0x00, 0x00, 0x00]
    }

    func br64TableModeCommand(enabled: Bool) -> [UInt8] {
        [0x05, 0x07, 0x00, 0x00, enabled ? 0x01 : 0x00]
    }

    func br64WorkModeCommand(_ workMode: BR64WorkMode, gear: UInt8 = 0) -> [UInt8] {
        [0x06, 0x05, 0x00, 0x00, workMode.rawValue, gear]
    }

    func br64LowTecStatusCommand(enabled: Bool) -> [UInt8] {
        [0x05, 0x06, 0x00, 0x00, enabled ? 0x01 : 0x00]
    }

    func br64LowTecTemperatureCommand(_ tempC: Int) -> [UInt8] {
        let clamped = max(-20, min(30, tempC))
        return [0x05, 0x06, 0x10, 0x00, UInt8(bitPattern: Int8(clamped))]
    }

    func setLowTec(enabled: Bool, peripheral: CBPeripheral) {
        guard is6Max, let writeChar else { return }
        let cmd = br64LowTecStatusCommand(enabled: enabled)
        let hexStr = cmd.map { String(format: "%02X", $0) }.joined(separator: " ")
        EventLogger.record("BLACKSHARK — writing low-TEC \(enabled ? "ON" : "OFF") [\(hexStr)]")
        reportedLowTecEnabled = enabled
        peripheral.writeValue(Data(cmd), for: writeChar, type: preferredWriteType)

        // Confirm hardware state right after the write settles.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.20) { [weak self, weak peripheral] in
            guard let self, let peripheral, let writeChar = self.writeChar else { return }
            peripheral.writeValue(Data([0x05, 0x06, 0x08, 0x00, 0x00]),
                                  for: writeChar,
                                  type: self.preferredWriteType)
        }
    }

    /// Maximum custom gear allowed by BR64 firmware based on `bytes[9]` USB-PD voltage tier.
    /// Ignores `0`, which the MCU transiently reports in its very first wake frame before PD settles.
    func br64MaxCustomGear(forInputVoltsTier tier: Int?) -> UInt8 {
        guard let tier, tier > 0 else { return 5 }
        if tier >= 15 { return 5 }
        if tier >= 12 { return 4 }
        if tier >= 9  { return 3 }
        return 1
    }

    /// Whether BR64 firmware permits Overclock (`0x01 0x00`) at the reported USB-PD tier (`>= 12`, i.e. 30W+).
    func br64AllowsOverclock(forInputVoltsTier tier: Int?) -> Bool {
        guard let tier, tier > 0 else { return true }
        return tier >= 12
    }

    func v2Intensity(for mode: CoolingMode, fanPercent: UInt8) -> UInt8 {
        let targetSpeed: UInt8 = mode.isOn ? min(fanPercent, 100) : 0
        switch mode.zone {
        case .off:    return 1
        case .low:    return (targetSpeed > 50) ? 2 : 1
        case .medium: return (targetSpeed >= 75) ? 4 : 3
        case .max:    return 5 // Gear 5: peak 35W on 5 Pro / 40W on 6 Max
        }
    }

    /// Builds ordered BLE write frames for a cooling mode + fan speed change.
    func coolingCommands(mode: CoolingMode, fanPercent: UInt8) -> [[UInt8]] {
        let targetSpeed: UInt8 = mode.isOn ? min(fanPercent, 100) : 0
        if usesV2Protocol {
            // Desk mode (`setTableMode`): [0x05, 0x07, 0x00, 0x00, 0x01] pauses TEC Peltier.
            if mode == .off {
                return [br64TableModeCommand(enabled: true)]
            }
            if is6Max {
                // In Turbo mode, the user can opt into BR64's factory firmware Overclock preset
                // (`0x01 0x00`, ~25W MCU-regulated curve) instead of Custom Gear 5 (`0x04 0x05`, 40W).
                // Requires negotiated USB-PD >= 30W (`vinTier >= 12`); falls back to capped Custom Gear
                // on weak chargers and auto-promotes once PD negotiates >= 12V.
                if preferNativeOverclock && mode == .max && targetSpeed == 100 {
                    if br64AllowsOverclock(forInputVoltsTier: latestInputVoltsTier) {
                        return [
                            br64TableModeCommand(enabled: false),
                            br64WorkModeCommand(.overclock, gear: 0x00)
                        ]
                    }
                    let cappedGear = min(5, br64MaxCustomGear(forInputVoltsTier: latestInputVoltsTier))
                    return [
                        br64TableModeCommand(enabled: false),
                        br64WorkModeCommand(.custom, gear: cappedGear)
                    ]
                }
                // Default hardware-verified peak on BR64 FW 1.1.9: Custom Gear 5 (`0x04 0x05`) delivers
                // the full 40W (`0x28`, ~5700 RPM) peak, whereas the Overclock preset (`0x01 0x00`)
                // stays capped at ~25W (`0x19`). Cap custom gear by negotiated USB-PD tier.
                let rawGear = v2Intensity(for: mode, fanPercent: targetSpeed)
                let cappedGear = min(rawGear, br64MaxCustomGear(forInputVoltsTier: latestInputVoltsTier))
                return [
                    br64TableModeCommand(enabled: false),
                    br64WorkModeCommand(.custom, gear: cappedGear)
                ]
            }
            let intensity = v2Intensity(for: mode, fanPercent: targetSpeed)
            return [
                [0x05, 0x07, 0x00, 0x00, 0x00],
                [0x06, 0x05, 0x00, 0x00, 0x04, intensity]
            ]
        }

        // Black Shark MagCooler 4 Pro (27W):
        // Independent Peltier power and fan speed (0-100 inverted, 0 = 0xFB)
        let fanVal: UInt8 = (targetSpeed == 0 || !mode.isOn) ? 0xFB : UInt8(100 - targetSpeed)
        let coolVal: UInt8
        if mode == .off {
            coolVal = 0xFB
        } else {
            switch mode.zone {
            case .off:    coolVal = 0xFB
            case .low:    coolVal = 0x4B // ~25%
            case .medium: coolVal = 0x28 // ~60%
            case .max:    coolVal = 0x00 // 100% full Peltier
            }
        }
        return [
            [0x05, 0x05, 0x00, 0x00, coolVal],
            [0x05, 0x02, 0x00, 0x00, fanVal]
        ]
    }

    /// Encodes the 16-byte V2 standard RGB parameter frame (`setLightingParams` for BR52 & BR64).
    /// Maps `LedEffect.DeviceEffect` (`1=rainbow`, `2=colorfulBreath`, `3=monochromeBreath`, `4=steady`).
    func v2LightParamFrame(effect: UInt8, color: RGB) -> [UInt8] {
        switch effect {
        case 1:
            // Rotating Rainbow (`mode = 0x07`, speed `1300 = 0x0514`, full-color slot `0x00`)
            return [
                0x10, 0x01, 0x10, 0x00,
                0x00, 0x07, 0x14, 0x05,
                0x64, 0x00,
                0x00, 0x00, 0x00,
                0x00, 0x00, 0x00
            ]
        case 2:
            // Dynamic Multi-Color Breath (`mode = 0x0A`, speed `7000 = 0x1B58`, dynamic slot `0x09`)
            return [
                0x10, 0x01, 0x10, 0x00,
                0x00, 0x0A, 0x58, 0x1B,
                0x64, 0x09,
                0x00, 0x00, 0x00,
                0x00, 0x00, 0x00
            ]
        case 3:
            // Monochrome Breath (`mode = 0x0A`, speed `7000 = 0x1B58`, single color slot `0x01`)
            return [
                0x10, 0x01, 0x10, 0x00,
                0x00, 0x0A, 0x58, 0x1B,
                0x64, 0x01,
                color.r, color.g, color.b,
                0x00, 0x00, 0x00
            ]
        default:
            // Steady Solid Glow (`mode = 0x09`, speed `255 = 0x00FF`, single color slot `0x01`)
            let r: UInt8 = (effect == 0) ? 0 : color.r
            let g: UInt8 = (effect == 0) ? 0 : color.g
            let b: UInt8 = (effect == 0) ? 0 : color.b
            return [
                0x10, 0x01, 0x10, 0x00,
                0x00, 0x09, 0xFF, 0x00,
                0x64, 0x01,
                r, g, b,
                0x00, 0x00, 0x00
            ]
        }
    }

    /// Convenience solid-color encoder (`LedEffect.DeviceEffect.steady`).
    func v2LightParamFrame(r: UInt8, g: UInt8, b: UInt8) -> [UInt8] {
        v2LightParamFrame(effect: 4, color: RGB(r: r, g: g, b: b))
    }

    /// Encodes V2 lighting mode switch (`0x00` standard, `0x03` off).
    func v2LightModeCommand(enabled: Bool) -> [UInt8] {
        [0x05, 0x01, 0x00, 0x00, enabled ? 0x00 : 0x03]
    }

    private func pollTelemetry() {
        guard let peripheral, let writeChar else { return }
        peripheral.writeValue(Data(telemetryPollCommand()), for: writeChar, type: preferredWriteType)
    }

    private var desiredMode: CoolingMode?
    private var desiredFanPercent: UInt8?

    func apply(mode: CoolingMode, fanPercent: UInt8, peripheral: CBPeripheral) {
        guard let writeChar else { return }
        let targetSpeed: UInt8 = mode.isOn ? min(fanPercent, 100) : 0
        desiredMode = mode
        desiredFanPercent = targetSpeed

        let frames = coolingCommands(mode: mode, fanPercent: targetSpeed)
        guard frames != lastAppliedCommands else { return }
        writeCoolingFrames(frames, writeChar: writeChar, peripheral: peripheral)
    }

    private func writeCoolingFrames(_ frames: [[UInt8]], writeChar: CBCharacteristic, peripheral: CBPeripheral) {
        lastAppliedCommands = frames
        let summary = frames.map { frame in
            frame.map { String(format: "%02X", $0) }.joined(separator: " ")
        }.joined(separator: " | ")
        EventLogger.record("BLACKSHARK — writing cooling [\(summary)] (vinTier=\(latestInputVoltsTier.map(String.init) ?? "nil"))")

        // Cancel any in-flight deferred command so a rapid off-command cannot be
        // overwritten 50ms later by an earlier power-on write.
        pendingWorkItem?.cancel()
        pendingWorkItem = nil

        guard let first = frames.first else { return }
        peripheral.writeValue(Data(first), for: writeChar, type: preferredWriteType)

        if frames.count > 1 {
            let second = Data(frames[1])
            let work = DispatchWorkItem { [weak self, weak peripheral] in
                guard let self, let peripheral, let writeChar = self.writeChar else { return }
                peripheral.writeValue(second, for: writeChar, type: self.preferredWriteType)
                if self.is6Max {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak peripheral] in
                        guard let self, let peripheral, let writeChar = self.writeChar else { return }
                        peripheral.writeValue(Data([0x05, 0x05, 0x08, 0x00, 0x00]),
                                              for: writeChar,
                                              type: self.preferredWriteType)
                    }
                }
            }
            pendingWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
        }
    }

    private func reapplyDesiredCoolingIfNeeded(peripheral: CBPeripheral) {
        guard is6Max, let desiredMode, let desiredFanPercent, let writeChar else { return }
        let frames = coolingCommands(mode: desiredMode, fanPercent: desiredFanPercent)
        guard frames != lastAppliedCommands else { return }
        writeCoolingFrames(frames, writeChar: writeChar, peripheral: peripheral)
    }

    /// Smooth software HSV animations for BR64 (`0x09` Steady Solid Glow @ 12.5 FPS):
    /// - Rainbow (`effect 1`): continuous 360° HSV sweep (`2.4°`/tick = 12s cycle)
    /// - Rainbow Pulse (`effect 2`): continuous HSV sweep (`1.8°`/tick) + cosine pulse (`22%..100%`, never turns off)
    /// - Monochrome Pulse (`effect 3`): fixed RGB + cosine pulse (`22%..100%`, never turns off)
    static let smoothRainbowInterval: TimeInterval = 0.08
    static let smoothRainbowStepDegrees: Double = 2.4
    static let smoothPulseRainbowStepDegrees: Double = 1.8
    static let pulseMinScale: Double = 0.22
    static let pulsePeriodSeconds: TimeInterval = 3.6
    private static let pulsePhaseStepRadians: Double = (2.0 * .pi) * (smoothRainbowInterval / pulsePeriodSeconds)

    /// Cosine breathing envelope strictly bounded to `[pulseMinScale, 1.0]` (`22%..100%`),
    /// so LEDs visibly pulse without ever extinguishing to black.
    static func pulseBrightnessScale(phaseRadians: Double) -> Double {
        let wave = 0.5 + 0.5 * cos(phaseRadians) // 1.0 at 0/2π, 0.0 at π
        return pulseMinScale + (1.0 - pulseMinScale) * wave
    }

    /// Scales a base RGB color by the non-extinguishing pulse envelope (`22%..100%`).
    static func scaledPulseColor(_ base: RGB, phaseRadians: Double) -> RGB {
        let scale = pulseBrightnessScale(phaseRadians: phaseRadians)
        func ch(_ v: UInt8) -> UInt8 {
            UInt8((Double(v) * scale).rounded().clamped(to: 0.0...255.0))
        }
        return RGB(r: ch(base.r), g: ch(base.g), b: ch(base.b))
    }

    /// Saturated HSV perimeter color (`S=1, V=1`, `max=255, min=0`) for smooth rainbow animation.
    static func smoothRainbowColor(hueDegrees: Double) -> RGB {
        var h = hueDegrees.truncatingRemainder(dividingBy: 360.0)
        if h < 0 { h += 360.0 }
        func ch(_ x: Double) -> UInt8 {
            UInt8((x * 255.0).rounded().clamped(to: 0.0...255.0))
        }
        if h < 60.0 {
            return RGB(r: 255, g: ch(h / 60.0), b: 0)
        } else if h < 120.0 {
            return RGB(r: ch((120.0 - h) / 60.0), g: 255, b: 0)
        } else if h < 180.0 {
            return RGB(r: 0, g: 255, b: ch((h - 120.0) / 60.0))
        } else if h < 240.0 {
            return RGB(r: 0, g: ch((240.0 - h) / 60.0), b: 255)
        } else if h < 300.0 {
            return RGB(r: ch((h - 240.0) / 60.0), g: 0, b: 255)
        } else {
            return RGB(r: 255, g: 0, b: ch((360.0 - h) / 60.0))
        }
    }

    private func startSmoothAnimation(_ animation: BR64SmoothAnimation,
                                      peripheral: CBPeripheral,
                                      delayFirstFrame: Bool) {
        stopSmoothAnimation()
        activeSmoothAnimation = animation

        let writeStep: () -> Void = { [weak self, weak peripheral] in
            guard let self, let peripheral, let writeChar = self.writeChar,
                  let current = self.activeSmoothAnimation else { return }
            let rgb: RGB
            switch current {
            case .rainbow:
                rgb = Self.smoothRainbowColor(hueDegrees: self.smoothRainbowHue)
                self.smoothRainbowHue = (self.smoothRainbowHue + Self.smoothRainbowStepDegrees)
                    .truncatingRemainder(dividingBy: 360.0)

            case .pulseRainbow:
                let base = Self.smoothRainbowColor(hueDegrees: self.smoothRainbowHue)
                rgb = Self.scaledPulseColor(base, phaseRadians: self.smoothPulsePhase)
                self.smoothRainbowHue = (self.smoothRainbowHue + Self.smoothPulseRainbowStepDegrees)
                    .truncatingRemainder(dividingBy: 360.0)
                self.smoothPulsePhase = (self.smoothPulsePhase + Self.pulsePhaseStepRadians)
                    .truncatingRemainder(dividingBy: 2.0 * .pi)

            case .pulseMonochrome(let base):
                rgb = Self.scaledPulseColor(base, phaseRadians: self.smoothPulsePhase)
                self.smoothPulsePhase = (self.smoothPulsePhase + Self.pulsePhaseStepRadians)
                    .truncatingRemainder(dividingBy: 2.0 * .pi)
            }
            let frame = self.v2LightParamFrame(effect: 4, color: rgb)
            self.lastAppliedLightFrame = frame
            peripheral.writeValue(Data(frame), for: writeChar, type: self.preferredWriteType)
        }

        let startTimer: () -> Void = { [weak self] in
            guard let self else { return }
            writeStep()
            let timer = Timer(timeInterval: Self.smoothRainbowInterval, repeats: true) { _ in
                writeStep()
            }
            RunLoop.main.add(timer, forMode: .common)
            self.smoothLightTimer = timer
        }

        if delayFirstFrame {
            let work = DispatchWorkItem { startTimer() }
            pendingLightWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
        } else {
            startTimer()
        }
    }

    private func stopSmoothAnimation() {
        smoothLightTimer?.invalidate()
        smoothLightTimer = nil
        activeSmoothAnimation = nil
    }

    func setLight(effect: UInt8, color: RGB, peripheral: CBPeripheral) {
        guard let writeChar else { return }

        let r = (effect == 0) ? 0 : color.r
        let g = (effect == 0) ? 0 : color.g
        let b = (effect == 0) ? 0 : color.b

        if is6Max {
            let requestedSmooth: BR64SmoothAnimation?
            switch effect {
            case 1: requestedSmooth = .rainbow
            case 2: requestedSmooth = .pulseRainbow
            case 3: requestedSmooth = .pulseMonochrome(color)
            default: requestedSmooth = nil
            }

            if let requestedSmooth {
                if smoothLightTimer != nil && lastLightingModeByte == 0x00 {
                    // Already animating: keep running uninterrupted across 30s heartbeats,
                    // and live-update the monochrome color if the user drags the hue slider.
                    if activeSmoothAnimation == requestedSmooth {
                        return
                    }
                    if case .pulseMonochrome = activeSmoothAnimation,
                       case .pulseMonochrome = requestedSmooth {
                        activeSmoothAnimation = requestedSmooth
                        return
                    }
                }
                pendingLightWorkItem?.cancel()
                pendingLightWorkItem = nil
                let needsModeEnable = (lastLightingModeByte != 0x00)
                if needsModeEnable {
                    lastLightingModeByte = 0x00
                    peripheral.writeValue(Data(v2LightModeCommand(enabled: true)), for: writeChar, type: preferredWriteType)
                }
                startSmoothAnimation(requestedSmooth, peripheral: peripheral, delayFirstFrame: needsModeEnable)
                return
            }

            stopSmoothAnimation()
            pendingLightWorkItem?.cancel()
            pendingLightWorkItem = nil

            let targetModeByte: UInt8 = (effect == 0) ? 0x03 : 0x00
            let paramBytes = v2LightParamFrame(effect: effect, color: color)
            let paramFrame = Data(paramBytes)
            if lastLightingModeByte != targetModeByte {
                lastLightingModeByte = targetModeByte
                lastAppliedLightFrame = (effect == 0) ? nil : paramBytes
                peripheral.writeValue(Data(v2LightModeCommand(enabled: effect != 0)), for: writeChar, type: preferredWriteType)
                if effect != 0 {
                    let work = DispatchWorkItem { [weak self, weak peripheral] in
                        guard let self, let peripheral, let writeChar = self.writeChar else { return }
                        peripheral.writeValue(paramFrame, for: writeChar, type: self.preferredWriteType)
                    }
                    pendingLightWorkItem = work
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
                }
            } else if effect != 0 {
                guard lastAppliedLightFrame != paramBytes else { return }
                lastAppliedLightFrame = paramBytes
                peripheral.writeValue(paramFrame, for: writeChar, type: preferredWriteType)
            }
            return
        }

        pendingLightWorkItem?.cancel()
        pendingLightWorkItem = nil

        if is5Pro {
            // 16-byte frame for 5 Pro
            peripheral.writeValue(Data(v2LightParamFrame(effect: effect, color: color)), for: writeChar, type: preferredWriteType)
        } else {
            // 47-byte frame for 4 Pro
            var bytes = [UInt8](repeating: 0, count: 47)
            bytes[0] = 0x2f
            bytes[1] = 0x01
            bytes[2] = 0x20
            bytes[4] = (effect == 0) ? 0x01 : 0x06 // Mode: 0x01 off, 0x06 steady color
            bytes[6] = 0xff
            bytes[7] = 0xff
            bytes[8] = 0xff
            bytes[10] = 0x01
            bytes[11] = r
            bytes[12] = g
            bytes[13] = b
            peripheral.writeValue(Data(bytes), for: writeChar, type: preferredWriteType)
        }
    }

    /// Whether the BR64 Peltier (TEC) is really drawing power, from hardware evidence only:
    /// a confirmed desk/table mode (`85 07 08 00 01`) means paused; otherwise live watts decide
    /// (`2W` = fan only / TEC idle, `8W..40W` = TEC running).
    static func br64TecActive(tableMode: Bool?, watts: Int?) -> Bool? {
        if tableMode == true { return false }
        if let watts { return watts >= 5 }
        return tableMode.map { !$0 }
    }

    /// Parses raw notification bytes from `0xA002`.
    func parseUpdate(_ bytes: [UInt8]) -> DriverUpdate {
        guard bytes.count > 2 else { return .none }

        // 1. V2 Telemetry frame (`BR64` 6 Max matches `bytes[1]==0x06 && bytes[2]==0x20`;
        //    `5 Pro` keeps `bytes[0]==0x89 && bytes[1]==0x06`)
        // Framing: <hdr> 06 20 00 <cold> <hot> <rpm-lo> <rpm-hi> [<power>] [<vin>] [<skin>]
        let isBR64Telemetry = is6Max && bytes[1] == 0x06 && bytes[2] == 0x20 && bytes.count >= 8
        let is5ProTelemetry = is5Pro && bytes[0] == 0x89 && bytes[1] == 0x06 && bytes.count > 8
        if isBR64Telemetry || is5ProTelemetry {
            let coldC = Int(Int8(bitPattern: bytes[4]))
            let hotC = Int(Int8(bitPattern: bytes[5]))
            let fanRPM = Int(bytes[6]) | (Int(bytes[7]) << 8)
            let watts: Int? = (isBR64Telemetry && bytes.count > 8) ? Int(bytes[8]) : nil
            let vinTier: Int? = (isBR64Telemetry && bytes.count > 9) ? Int(bytes[9]) : nil
            if let vinTier {
                latestInputVoltsTier = vinTier
            }

            let telemetry = CoolerTelemetry(
                coldC: coldC,
                hotC: hotC,
                ambientC: 0,
                fanRPM: fanRPM,
                watts: watts,
                inputVoltsTier: vinTier,
                tecActive: isBR64Telemetry ? Self.br64TecActive(tableMode: reportedTableMode, watts: watts) : nil
            )
            return .telemetry(telemetry)
        }

        // 2. BR64 query state reports (`bytes[2] == 0x08` only; `0x00` frames are write ACKs)
        if is6Max {
            if bytes[1] == 0x05 && bytes[2] == 0x08 && bytes.count >= 6 {
                let modeByte = bytes[4]
                let gear = bytes[5]
                reportedWorkMode = BR64WorkMode(rawValue: modeByte)
                reportedWorkGear = gear
                switch modeByte {
                case BR64WorkMode.overclock.rawValue:
                    return .mode(.max)
                case BR64WorkMode.ai.rawValue:
                    return .mode(.medium)
                case BR64WorkMode.silent.rawValue:
                    return .mode(.low)
                case BR64WorkMode.custom.rawValue:
                    if gear >= 5 { return .mode(.max) }
                    if gear >= 3 { return .mode(.medium) }
                    return .mode(.low)
                default:
                    return .none
                }
            }
            if bytes[1] == 0x07 && bytes[2] == 0x08 && bytes.count >= 5 {
                reportedTableMode = (bytes[4] == 0x01)
                return bytes[4] == 0x01 ? .mode(.off) : .none
            }
            if bytes[1] == 0x06 && (bytes[2] == 0x08 || bytes[2] == 0x18) && bytes.count >= 5 {
                let enabled = (bytes[4] == 0x01)
                reportedLowTecEnabled = enabled
                return .lowTec(enabled)
            }
        }

        // 3. MagCooler 4 Pro Telemetry frame (06 00)
        if !usesV2Protocol && bytes[1] == 0x06 && bytes[2] == 0x00 {
            guard bytes.count > 7 else { return .none }
            let coldC = Int(Int8(bitPattern: bytes[5]))
            let hotC = Int(Int8(bitPattern: bytes[7]))

            let telemetry = CoolerTelemetry(
                coldC: coldC,
                hotC: hotC,
                ambientC: 0,
                fanRPM: nil
            )
            return .telemetry(telemetry)
        }

        // 4. Fan status report (02 10)
        if bytes[1] == 0x02 && bytes[2] == 0x10, bytes.count > 4 {
            let speed = max(0, min(100, 100 - Int(bytes[4])))
            return .fan(UInt8(speed))
        }

        return .none
    }

    func handleCharacteristicUpdate(characteristic: CBCharacteristic, peripheral: CBPeripheral) -> DriverUpdate {
        let isReadChar = characteristic.uuid == readCharacteristicUUID
            || characteristic.uuid == Self.sigReadCharacteristicUUID
            || characteristic.uuid.uuidString.lowercased().contains("a002")
        guard isReadChar, let data = characteristic.value else { return .none }
        let rawBytes = [UInt8](data)
        let update = parseUpdate(rawBytes)
        let hexStr = rawBytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        if case .telemetry(let telem) = update {
            let now = Date().timeIntervalSince1970
            let key = "\(telem.watts ?? -1)|\(telem.inputVoltsTier ?? -1)|\(telem.coldC)|\(telem.hotC)|\(telem.fanRPM ?? -1)"
            if lastLoggedTelemetryKey == nil
                || (telem.watts.map(String.init) != lastLoggedTelemetryKey?.split(separator: "|").first.map(String.init))
                || (now - lastLoggedTelemetryTime >= 15.0 && key != lastLoggedTelemetryKey) {
                lastLoggedTelemetryKey = key
                lastLoggedTelemetryTime = now
                EventLogger.record("BLACKSHARK — telemetry [\(rawBytes.count)B]: \(hexStr) -> cold=\(telem.coldC)°C hot=\(telem.hotC)°C rpm=\(telem.fanRPM ?? 0) watts=\(telem.watts.map(String.init) ?? "nil")W vinTier=\(telem.inputVoltsTier.map(String.init) ?? "nil")")
            }
            reapplyDesiredCoolingIfNeeded(peripheral: peripheral)
        } else {
            // Suppress routine lighting-parameter write ACKs (`85 01 10 00 01`) to avoid log spam during 12.5 FPS smooth rainbow.
            let isRoutineLightAck = rawBytes.count == 5
                && rawBytes[1] == 0x01
                && rawBytes[2] == 0x10
                && rawBytes[4] == 0x01
            if !isRoutineLightAck {
                EventLogger.record("BLACKSHARK — rx [\(rawBytes.count)B]: \(hexStr)")
            }
        }
        return update
    }

    func disconnect() {
        telemetryPollTimer?.invalidate()
        telemetryPollTimer = nil
        stopSmoothAnimation()
        smoothRainbowHue = 0.0
        smoothPulsePhase = 0.0
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        pendingLightWorkItem?.cancel()
        pendingLightWorkItem = nil
        initQueryWorkItems.forEach { $0.cancel() }
        initQueryWorkItems.removeAll()
        desiredMode = nil
        desiredFanPercent = nil
        lastAppliedCommands = nil
        lastLightingModeByte = nil
        lastAppliedLightFrame = nil
        lastLoggedTelemetryKey = nil
        lastLoggedTelemetryTime = 0
        latestInputVoltsTier = nil
        reportedWorkMode = nil
        reportedWorkGear = nil
        reportedLowTecEnabled = nil
        reportedTableMode = nil
        preferNativeOverclock = false
        writeChar = nil
        readChar = nil
        peripheral = nil
    }
}
