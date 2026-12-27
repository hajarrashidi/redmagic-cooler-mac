import Foundation

/// Which connected cooler(s) the menu's Cooling and Light panels currently address.
enum ControlTarget: Equatable {
    case all
    case single(UUID)
}

/// Independent persisted control settings for one cooler in Multi-Cooler mode.
///
/// Each connected cooler carries its own cooling loop (`auto` / `manual` / `turbo`),
/// manual slider position, manual auto-off timeout, and LED configuration so users can
/// run e.g. a Black Shark 6 Max in Auto + Thermal LED alongside a REDMAGIC 5 Pro in
/// Manual 60% + Rainbow or LED Off — while `"Todos"` broadcasts edits to every cooler.
struct CoolerControlConfig: Codable, Equatable {
    var appModeRaw: String
    var turboPresetRaw: String
    var manualStep: Int
    var manualTimeoutHours: Int
    var ledEffectRaw: Int
    var breathStyleRaw: String
    var ledHue: Double

    var appMode: AppMode {
        get { AppMode(persisted: appModeRaw) }
        set { appModeRaw = newValue.rawValue }
    }

    var turboPreset: TurboPreset {
        get { TurboPreset(persisted: turboPresetRaw) }
        set { turboPresetRaw = newValue.rawValue }
    }

    var manualTimeout: ManualTimer.Timeout {
        get { ManualTimer.Timeout(persisted: manualTimeoutHours) }
        set { manualTimeoutHours = newValue.rawValue }
    }

    var ledEffect: LedEffect {
        get { LedEffect(rawValue: ledEffectRaw) ?? .auto }
        set { ledEffectRaw = newValue.rawValue }
    }

    var breathStyle: BreathStyle {
        get { BreathStyle(persisted: breathStyleRaw) }
        set { breathStyleRaw = newValue.rawValue }
    }

    var pickedColor: RGB { RGB(hue: ledHue) }

    var usesPickedColor: Bool {
        ledEffect.usesPickedColor(breathStyle: breathStyle)
    }

    enum CodingKeys: String, CodingKey {
        case appModeRaw
        case turboPresetRaw
        case manualStep
        case manualTimeoutHours
        case ledEffectRaw
        case breathStyleRaw
        case ledHue
    }

    init(appMode: AppMode = .auto,
         turboPreset: TurboPreset = .maxPower,
         manualStep: Int = CoolingSliderView.defaultStep,
         manualTimeout: ManualTimer.Timeout = .oneHour,
         ledEffect: LedEffect = .auto,
         breathStyle: BreathStyle = .colorful,
         ledHue: Double = 0.0) {
        self.appModeRaw = appMode.rawValue
        self.turboPresetRaw = turboPreset.rawValue
        self.manualStep = manualStep.clamped(to: CoolingSliderView.indexRange)
        self.manualTimeoutHours = manualTimeout.rawValue
        self.ledEffectRaw = ledEffect.rawValue
        self.breathStyleRaw = breathStyle.rawValue
        self.ledHue = ledHue.clamped(to: 0...1)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let modeRaw = try c.decodeIfPresent(String.self, forKey: .appModeRaw)
        let presetRaw = try c.decodeIfPresent(String.self, forKey: .turboPresetRaw)
        let step = try c.decodeIfPresent(Int.self, forKey: .manualStep) ?? CoolingSliderView.defaultStep
        let timeoutHours = try c.decodeIfPresent(Int.self, forKey: .manualTimeoutHours) ?? ManualTimer.Timeout.oneHour.rawValue
        let effectRaw = try c.decodeIfPresent(Int.self, forKey: .ledEffectRaw) ?? LedEffect.auto.rawValue
        let breathRaw = try c.decodeIfPresent(String.self, forKey: .breathStyleRaw)
        let hue = try c.decodeIfPresent(Double.self, forKey: .ledHue) ?? 0.0

        self.appModeRaw = AppMode(persisted: modeRaw).rawValue
        self.turboPresetRaw = TurboPreset(persisted: presetRaw).rawValue
        self.manualStep = step.clamped(to: CoolingSliderView.indexRange)
        self.manualTimeoutHours = ManualTimer.Timeout(persisted: timeoutHours).rawValue
        self.ledEffectRaw = (LedEffect(rawValue: effectRaw) ?? .auto).rawValue
        self.breathStyleRaw = BreathStyle(persisted: breathRaw).rawValue
        self.ledHue = hue.clamped(to: 0...1)
    }
}

/// Persists per-cooler configurations by peripheral UUID string in `UserDefaults`.
enum CoolerConfigStore {

    static func loadAll(defaults: UserDefaults = .standard) -> [String: CoolerControlConfig] {
        guard let data = defaults.data(forKey: Config.Key.coolerConfigs),
              let decoded = try? JSONDecoder().decode([String: CoolerControlConfig].self, from: data) else {
            return [:]
        }
        return decoded
    }

    static func saveAll(_ configs: [String: CoolerControlConfig], defaults: UserDefaults = .standard) {
        if configs.isEmpty {
            defaults.removeObject(forKey: Config.Key.coolerConfigs)
        } else if let data = try? JSONEncoder().encode(configs) {
            defaults.set(data, forKey: Config.Key.coolerConfigs)
        }
    }

    /// Generates concise, unique tab labels for a list of connected coolers
    /// (e.g. `"6 Max"`, `"5 Pro"`, disambiguating duplicates as `"BS 5 Pro"` / `"RM 5 Pro"` or `"6 Max #1"` / `"6 Max #2"`).
    static func tabLabels(for coolers: [CoolerBLEManager.ConnectedCoolerInfo]) -> [(id: UUID, label: String)] {
        let baseLabels = coolers.map { shortModelName(for: $0.profile) }
        let baseCounts = Dictionary(grouping: baseLabels, by: { $0 }).mapValues(\.count)

        let disambiguated = zip(coolers, baseLabels).map { cooler, base -> String in
            guard (baseCounts[base] ?? 0) > 1 else { return base }
            let prefix = brandPrefix(for: cooler.profile.brand)
            return "\(prefix) \(base)"
        }
        let finalCounts = Dictionary(grouping: disambiguated, by: { $0 }).mapValues(\.count)

        var seen: [String: Int] = [:]
        return zip(coolers, disambiguated).map { cooler, label in
            if (finalCounts[label] ?? 0) > 1 {
                let n = (seen[label] ?? 0) + 1
                seen[label] = n
                return (id: cooler.id, label: "\(label) #\(n)")
            }
            return (id: cooler.id, label: label)
        }
    }

    static func shortModelName(for profile: DeviceProfile) -> String {
        let raw = profile.modelName
        if raw.contains("6 Pro+") || raw.contains("6pro+") { return "6 Pro+" }
        if raw.contains("6 Max")  || raw.contains("6Max")  { return "6 Max" }
        if raw.contains("8 Pro")  || raw.contains("Cryo 8"){ return "8 Pro" }
        if raw.contains("6 Pro")                           { return "6 Pro" }
        if raw.contains("5 Pro")                           { return "5 Pro" }
        if raw.contains("4 Pro")                           { return "4 Pro" }
        if raw.contains("B8X")                             { return "B8X" }
        if raw.contains("B7X")                             { return "B7X" }
        if raw.contains("2 Pro")                           { return "2 Pro" }
        if raw.contains("CX08")                            { return "CX08" }
        if raw.contains("CX07")                            { return "CX07" }
        if raw.contains("45W")                             { return "OP 45W" }
        if raw.contains("27W")                             { return "OP 27W" }
        return String(raw.prefix(10))
    }

    private static func brandPrefix(for brand: String) -> String {
        switch brand {
        case "Black Shark": return "BS"
        case "REDMAGIC":    return "RM"
        case "Flydigi":     return "FD"
        case "OnePlus":     return "OP"
        case "iQOO":        return "iQ"
        default:            return String(brand.prefix(2)).uppercased()
        }
    }
}
