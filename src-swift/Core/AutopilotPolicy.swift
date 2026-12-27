import Foundation

/// Discrete Cooling Tiers for the Deterministic Step-Ladder Engine.
enum CoolingTier: Int, Comparable, CaseIterable {
    case standby = 0
    case tier1_low = 1
    case tier2_med = 2
    case tier3_high = 3
    case tier4_turbo = 4

    static func < (lhs: CoolingTier, rhs: CoolingTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var fanPercent: UInt8 {
        switch self {
        case .standby:     return 0
        case .tier1_low:   return 40
        case .tier2_med:   return 60
        case .tier3_high:  return 80
        case .tier4_turbo: return 100
        }
    }

    var mode: CoolingMode {
        switch self {
        case .standby:     return .off
        case .tier1_low:   return .low
        case .tier2_med:   return .medium
        case .tier3_high:  return .medium
        case .tier4_turbo: return .max
        }
    }

    var label: String {
        switch self {
        case .standby:     return "Standby (Off)"
        case .tier1_low:   return "Tier 1 — Quiet (40%)"
        case .tier2_med:   return "Tier 2 — Balanced (60%)"
        case .tier3_high:  return "Tier 3 — High (80%)"
        case .tier4_turbo: return "Tier 4 — Turbo (100%)"
        }
    }
}

enum AutoProfile: String, CaseIterable {
    case stepLadder = "Step-Ladder"
    case balanced = "Balanced"
    case smartMax = "Smart Max"

    var caption: String {
        switch self {
        case .stepLadder:
            return "Deterministic 4-stage ladder (40°/46°/52°/58°C; 40W+: 40°/50°/60°/>70°C) with anti-chattering dwell and safety."
        case .balanced:
            return "Quiet min power below threshold. Progressive ramp up to 100% when threshold is reached."
        case .smartMax:
            return "Quiet min power below threshold. Immediate 100% max boost when threshold is reached."
        }
    }
}

/// Cooling curve profile selected by the cooler's rated TEC power.
/// Coolers rated `< 40W` keep the classic `40°/46°/52°/58°C` ladder, while
/// `40W+` coolers (e.g. Black Shark 6 Max 40W, REDMAGIC 6 Pro+ 40W, OnePlus 45W)
/// run a quieter `40°/50°/60°/>70°C` curve so 40W peak engages strictly above 70°C.
enum StepLadderCurve: Equatable, Hashable {
    case standard
    case highPower40W

    static func forProfile(_ profile: DeviceProfile?) -> StepLadderCurve {
        guard let profile else { return .standard }
        return forRatedWatts(profile.ratedWatts)
    }

    static func forRatedWatts(_ ratedWatts: Int) -> StepLadderCurve {
        ratedWatts >= Config.Autopilot.highPowerWattsThreshold ? .highPower40W : .standard
    }

    var tier1TriggerC: Double {
        switch self {
        case .standard:     return Config.Autopilot.tier1TriggerC
        case .highPower40W: return Config.Autopilot.highPowerTier1TriggerC
        }
    }

    var tier2TriggerC: Double {
        switch self {
        case .standard:     return Config.Autopilot.tier2TriggerC
        case .highPower40W: return Config.Autopilot.highPowerTier2TriggerC
        }
    }

    var tier3TriggerC: Double {
        switch self {
        case .standard:     return Config.Autopilot.tier3TriggerC
        case .highPower40W: return Config.Autopilot.highPowerTier3TriggerC
        }
    }

    var tier4TriggerC: Double {
        switch self {
        case .standard:     return Config.Autopilot.tier4TriggerC
        case .highPower40W: return Config.Autopilot.highPowerTier4TriggerC
        }
    }

    /// On 40W+ coolers, Tier 4 (40W / 100% Max) engages strictly ABOVE 70.0°C (`dieC > 70.0`).
    var tier4StrictGreater: Bool {
        self == .highPower40W
    }

    var tier1ReleaseC: Double {
        switch self {
        case .standard:     return Config.Autopilot.tier1ReleaseC
        case .highPower40W: return Config.Autopilot.highPowerTier1ReleaseC
        }
    }

    var tier2ReleaseC: Double {
        switch self {
        case .standard:     return Config.Autopilot.tier2ReleaseC
        case .highPower40W: return Config.Autopilot.highPowerTier2ReleaseC
        }
    }

    var tier3ReleaseC: Double {
        switch self {
        case .standard:     return Config.Autopilot.tier3ReleaseC
        case .highPower40W: return Config.Autopilot.highPowerTier3ReleaseC
        }
    }

    var tier4ReleaseC: Double {
        switch self {
        case .standard:     return Config.Autopilot.tier4ReleaseC
        case .highPower40W: return Config.Autopilot.highPowerTier4ReleaseC
        }
    }

    func triggersTier4(at dieC: Double) -> Bool {
        tier4StrictGreater ? (dieC > tier4TriggerC) : (dieC >= tier4TriggerC)
    }
}

/// Thermal calibration thresholds for Mac families based on Apple Silicon thermal envelopes.
struct MacThermalThresholds {
    let blueMaxC: Double
    let yellowC: Double
    let orangeC: Double
    let redMinC: Double
}

enum MacThermalProfile {
    static func thresholds(for model: String) -> MacThermalThresholds {
        let lower = model.lowercased()
        if lower.contains("studio") || lower.contains("mini") || (lower.contains("pro") && !lower.contains("macbook")) {
            // Mac Studio / Mac mini / Mac Pro: massive active desktop heatsinks; <58°C blue, 58-68°C yellow, 68-78°C orange, >=85°C red
            return MacThermalThresholds(blueMaxC: 58.0, yellowC: 68.0, orangeC: 78.0, redMinC: 85.0)
        } else if lower.contains("air") {
            // MacBook Air: fanless passive chassis; <65°C cold/nominal (blue), 65-75°C yellow, 75-85°C orange, >=88°C red
            return MacThermalThresholds(blueMaxC: 65.0, yellowC: 75.0, orangeC: 85.0, redMinC: 88.0)
        } else if lower.contains("macbook") {
            // MacBook Pro: internal active fans; <68°C cold/nominal (blue), 68-78°C yellow, 78-88°C orange, >=90°C red
            return MacThermalThresholds(blueMaxC: 68.0, yellowC: 78.0, orangeC: 88.0, redMinC: 90.0)
        } else {
            return MacThermalThresholds(blueMaxC: 65.0, yellowC: 75.0, orangeC: 85.0, redMinC: 88.0)
        }
    }
}

/// Decides cooling intensity from Mac die temperature and macOS thermal pressure.
///
/// Implements the deterministic 4-stage Step-Ladder thermal engine with wide asymmetric
/// anti-chattering release buffers (up to 8°C release buffer) and dynamic dwell timing
/// with thermal velocity (dT/dt) fast bypass.
final class AutopilotPolicy {

    struct Tier: Equatable {
        let mode: CoolingMode
        let fanPercent: UInt8
        let label: String
        let coolingTier: CoolingTier?

        init(mode: CoolingMode, fanPercent: UInt8, label: String, coolingTier: CoolingTier? = nil) {
            self.mode = mode
            self.fanPercent = fanPercent
            self.label = label
            self.coolingTier = coolingTier
        }
    }

    static let tiers: [Tier] = [
        Tier(mode: .off,    fanPercent: 0,   label: "off",     coolingTier: .standby),
        Tier(mode: .low,    fanPercent: 40,  label: "low",     coolingTier: .tier1_low),
        Tier(mode: .medium, fanPercent: 60,  label: "medium",  coolingTier: .tier2_med),
        Tier(mode: .medium, fanPercent: 80,  label: "high",    coolingTier: .tier3_high),
        Tier(mode: .max,    fanPercent: 100, label: "turbo",   coolingTier: .tier4_turbo),
    ]

    struct Decision {
        let tier: Tier
        let reason: String
    }

    // ── State ────────────────────────────────────────────────────────────────

    let curve: StepLadderCurve
    private(set) var currentTier: CoolingTier = .standby
    private(set) var isStandby: Bool = true
    private(set) var profile: AutoProfile = .stepLadder

    // Timing and Dwell state
    private var pendingTier: CoolingTier? = nil
    private var pendingTierStartTime: TimeInterval = 0
    private var pendingIsFastDwell: Bool = false
    private var lastTierChangeTime: TimeInterval = 0
    private var lastEvaluatedTempC: Double? = nil
    private var lastEvaluatedTime: TimeInterval = 0
    private var pendingWakeStartTime: TimeInterval = 0

    // Configuration / Compatibility
    private(set) var engageC: Double
    private(set) var shutoffC: Double
    private(set) var minFanPercent: UInt8 = 40
    private(set) var hysteresisC: Double = Config.Autopilot.hysteresisC

    /// The temperature the Mac must reach to exit Standby and resume active cooling.
    var wakeThresholdC: Double {
        return curve.tier1TriggerC
    }

    init(curve: StepLadderCurve = .standard,
         engageC: Double? = nil,
         shutoffC: Double? = nil,
         minFanPercent: UInt8 = 40,
         dwell: TimeInterval = Config.Autopilot.stepDownDwellSeconds,
         hysteresisC: Double = Config.Autopilot.hysteresisC,
         shutoffFloorC: Double? = nil) {
        self.curve = curve
        self.engageC = engageC ?? curve.tier1TriggerC
        self.shutoffC = shutoffC ?? curve.tier1ReleaseC
        self.minFanPercent = minFanPercent.clamped(to: 40...100)
        self.hysteresisC = hysteresisC
    }

    func setProfile(_ profile: AutoProfile) {
        self.profile = profile
    }

    func setEngage(_ celsius: Double) {
        self.engageC = celsius
    }

    func setShutoff(_ celsius: Double) {
        self.shutoffC = celsius
    }

    func setMinFanPercent(_ percent: UInt8) {
        self.minFanPercent = percent.clamped(to: 40...100)
    }

    func setHysteresis(_ celsius: Double) {
        self.hysteresisC = max(0.0, celsius)
    }

    func resetStandby(isStandby: Bool = true) {
        self.isStandby = isStandby
        self.currentTier = isStandby ? .standby : .tier1_low
        self.pendingTier = nil
        self.pendingTierStartTime = 0
        self.pendingWakeStartTime = 0
    }

    func setTier(_ tier: CoolingTier) {
        self.currentTier = tier
        self.isStandby = (tier == .standby)
        self.pendingTier = nil
        self.pendingTierStartTime = 0
        self.pendingWakeStartTime = 0
    }

    // ── Candidate Tier Calculation ───────────────────────────────────────────

    /// Calculates which tier the temperature qualifies for, respecting asymmetric hysteresis.
    func candidateTier(for dieC: Double, current: CoolingTier) -> CoolingTier {
        // Step-Up Triggers: Any temperature crossing an upper threshold qualifies immediately
        if curve.triggersTier4(at: dieC) {
            return .tier4_turbo
        }
        if dieC >= curve.tier3TriggerC && current < .tier4_turbo {
            return .tier3_high
        }
        if dieC >= curve.tier2TriggerC && current < .tier3_high {
            return .tier2_med
        }
        if dieC >= curve.tier1TriggerC && current < .tier2_med {
            return .tier1_low
        }

        // Asymmetric Step-Down Release Thresholds:
        if current == .tier4_turbo {
            if dieC >= curve.tier4ReleaseC { return .tier4_turbo }
            if dieC >= curve.tier3ReleaseC { return .tier3_high }
            if dieC >= curve.tier2ReleaseC { return .tier2_med }
            if dieC >= curve.tier1ReleaseC { return .tier1_low }
            return .standby
        }

        if current == .tier3_high {
            if dieC >= curve.tier3ReleaseC { return .tier3_high }
            if dieC >= curve.tier2ReleaseC { return .tier2_med }
            if dieC >= curve.tier1ReleaseC { return .tier1_low }
            return .standby
        }

        if current == .tier2_med {
            if dieC >= curve.tier2ReleaseC { return .tier2_med }
            if dieC >= curve.tier1ReleaseC { return .tier1_low }
            return .standby
        }

        if current == .tier1_low {
            if dieC >= curve.tier1ReleaseC { return .tier1_low }
            return .standby
        }

        // Current is Standby: holds Standby until dieC >= curve.tier1TriggerC (40°C)
        return .standby
    }

    // ── Evaluation ───────────────────────────────────────────────────────────

    func evaluate(thermalState: ThermalState,
                  dieC: Double?,
                  now: TimeInterval = 0) -> Decision {
        let currentTime = (now > 0) ? now : Date().timeIntervalSince1970

        guard let dieC else {
            isStandby = true
            currentTier = .standby
            pendingTier = nil
            return Decision(tier: Tier(mode: .off, fanPercent: 0, label: "off", coolingTier: .standby),
                            reason: "Mac temperature unavailable")
        }

        // Safety override for critical thermal pressure
        if thermalState == .critical {
            isStandby = false
            currentTier = .tier4_turbo
            pendingTier = nil
            lastTierChangeTime = currentTime
            return Decision(tier: Tier(mode: .max, fanPercent: 100, label: "emergency max", coolingTier: .tier4_turbo),
                            reason: "Mac \(Int(round(dieC)))°C (critical)")
        }

        // Universal Condensation Cutoff: Die below 36.0°C forces Standby
        if dieC < Config.Safety.condensationCutoffC {
            isStandby = true
            currentTier = .standby
            pendingTier = nil
            return Decision(tier: Tier(mode: .off, fanPercent: 0, label: "Standby (< 36°C Safety)", coolingTier: .standby),
                            reason: "Mac \(String(format: "%.0f°C", dieC)) (Safety Intercept)")
        }

        // Thermal Velocity (dT/dt) Calculation:
        var isRapidlyCooling = false
        if let lastT = lastEvaluatedTempC, lastEvaluatedTime > 0, currentTime > lastEvaluatedTime {
            let dt = currentTime - lastEvaluatedTime
            if dt > 0.05 {
                let dT = dieC - lastT
                let rate = dT / dt // °C / second
                if rate <= Config.Autopilot.velocityBypassRateCPerSec {
                    isRapidlyCooling = true
                }
            }
        }
        lastEvaluatedTempC = dieC
        lastEvaluatedTime = currentTime

        // Determine Candidate Tier
        var candidate = candidateTier(for: dieC, current: currentTier)

        // Enforce macOS thermal pressure floors (.serious -> Tier 2, .critical handled above)
        if candidate < thermalState.tierFloor {
            candidate = thermalState.tierFloor
        }

        if candidate > currentTier {
            // Standby -> Tier 1 Anti-Spike Dwell:
            // Require temperature >= 40.0°C to be confirmed for standbyWakeDwellSeconds (4.0s)
            // before waking the cooler, rejecting transient 1-second micro-spikes on idle Mac.
            // Urgent heat (>= tier2TriggerC or .serious/.critical) bypasses dwell immediately.
            let isStandbyToTier1 = (currentTier == .standby && candidate == .tier1_low)
            let isUrgent = (dieC >= curve.tier2TriggerC || thermalState == .serious || thermalState == .critical)

            if isStandbyToTier1 && !isUrgent {
                if pendingWakeStartTime == 0 {
                    pendingWakeStartTime = currentTime
                }
                let elapsedWake = currentTime - pendingWakeStartTime
                if elapsedWake < Config.Autopilot.standbyWakeDwellSeconds {
                    // Hold Standby while confirming spike
                    pendingTier = nil
                    pendingTierStartTime = 0
                    pendingIsFastDwell = false
                    isStandby = true
                    let tempStr = String(format: "%.1f°C", dieC)
                    let tierObj = Tier(mode: currentTier.mode,
                                       fanPercent: currentTier.fanPercent,
                                       label: currentTier.label,
                                       coolingTier: currentTier)
                    return Decision(tier: tierObj,
                                    reason: "Mac \(tempStr) (confirming standby wake \(String(format: "%.0fs", max(0, Config.Autopilot.standbyWakeDwellSeconds - elapsedWake))))")
                }
            }

            // STEP-UP: Immediate execution once confirmed or urgent
            pendingWakeStartTime = 0
            currentTier = candidate
            pendingTier = nil
            pendingTierStartTime = 0
            pendingIsFastDwell = false
            lastTierChangeTime = currentTime
            isStandby = (currentTier == .standby)
        } else {
            pendingWakeStartTime = 0
            if candidate < currentTier {
                // STEP-DOWN: Enforce dwell unless rapid cooling bypasses it
                if isRapidlyCooling {
                    pendingIsFastDwell = true
                }

                if pendingTier != candidate {
                    pendingTier = candidate
                    pendingTierStartTime = currentTime
                    if isRapidlyCooling {
                        pendingIsFastDwell = true
                    }
                }

                let requiredDwell = pendingIsFastDwell ? Config.Autopilot.fastDwellSeconds : Config.Autopilot.stepDownDwellSeconds
                let elapsed = currentTime - pendingTierStartTime
                if elapsed >= requiredDwell {
                    currentTier = candidate
                    pendingTier = nil
                    pendingTierStartTime = 0
                    pendingIsFastDwell = false
                    lastTierChangeTime = currentTime
                    isStandby = (currentTier == .standby)
                }
                // While dwelling, currentTier is held!
            } else {
                // Equal: No change, clear any stale pending step-down
                pendingTier = nil
                pendingTierStartTime = 0
                pendingIsFastDwell = false
                isStandby = (currentTier == .standby)
            }
        }

        let tempStr = String(format: "%.1f°C", dieC)
        let tierObj = Tier(mode: currentTier.mode,
                           fanPercent: currentTier.fanPercent,
                           label: currentTier.label,
                           coolingTier: currentTier)

        return Decision(tier: tierObj,
                        reason: "Mac \(tempStr) (\(thermalState.rawValue))")
    }

    private static func hsvPerimeterColor(hueDegrees hRaw: Double) -> RGB {
        let h = hRaw.clamped(to: 0.0...360.0)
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

    /// Calculates realistic thermal LED colour based on host Mac hardware family.
    /// Thermal scale: Azul (frio/mínimo) -> Amarelo (moderado) -> Laranja (sustentado) -> Vermelho (crítico).
    func heatColor(for dieC: Double?, macModel: String = SystemInfo.macModel) -> RGB {
        let t = MacThermalProfile.thresholds(for: macModel)
        guard let dieC else {
            return RGB(r: 0, g: 100, b: 255)
        }

        if dieC <= t.blueMaxC {
            // 1. Azul Puro / Frio
            return RGB(r: 0, g: 100, b: 255)
        } else if dieC <= t.yellowC {
            // 2. Transição Azul (0,100,255 -> 216.47°) -> Amarelo (255,220,0 -> 51.76°) no perímetro HSV (S=1, V=1)
            let f = ((dieC - t.blueMaxC) / (t.yellowC - t.blueMaxC)).clamped(to: 0.0...1.0)
            let hStart = 240.0 - 60.0 * (100.0 / 255.0) // 216.470588° -> RGB(0, 100, 255)
            let hEnd   = 60.0 * (220.0 / 255.0)         //  51.764706° -> RGB(255, 220, 0)
            return Self.hsvPerimeterColor(hueDegrees: hStart + (hEnd - hStart) * f)
        } else if dieC <= t.orangeC {
            // 3. Transição Amarelo -> Laranja
            let f = (dieC - t.yellowC) / (t.orangeC - t.yellowC)
            let g = UInt8((220.0 - 120.0 * f).rounded().clamped(to: 0...255))
            return RGB(r: 255, g: g, b: 0)
        } else if dieC < t.redMinC {
            // 4. Transição Laranja -> Vermelho
            let f = (dieC - t.orangeC) / (t.redMinC - t.orangeC)
            let g = UInt8((100.0 * (1.0 - f)).rounded().clamped(to: 0...255))
            return RGB(r: 255, g: g, b: 0)
        } else {
            // 5. Vermelho Puro / Crítico
            return RGB(r: 255, g: 0, b: 0)
        }
    }
}
