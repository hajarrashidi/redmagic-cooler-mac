import Foundation

/// Protective cooling ceiling applied when a cooler's hot-side heatsink sensor (`hotC`)
/// approaches the hardware's internal OTP shutdown (~60°C on Black Shark 6 Max / BR64).
///
/// Stepping down one level at a time (`40W → 25W → 18W → 8W`) keeps the cooler running
/// continuously instead of tripping the MCU's 60°C power-off loop, and recovers one level
/// at a time only after `hotC` cools to `<= 51°C` for 20 seconds.
enum HotSideCapLevel: Int, Comparable, CaseIterable {
    case tier1_low  = 1 // 40% / .low    (~8W on BR64 Gear 1)
    case tier2_med  = 2 // 60% / .medium (~18W on BR64 Gear 3)
    case tier3_high = 3 // 80% / .medium (~25W on BR64 Gear 4)
    case unlimited  = 4 // No hot-side restriction (100% / 40W)

    static func < (lhs: HotSideCapLevel, rhs: HotSideCapLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    var steppedDown: HotSideCapLevel {
        HotSideCapLevel(rawValue: max(Self.tier1_low.rawValue, rawValue - 1)) ?? .tier1_low
    }

    var steppedUp: HotSideCapLevel {
        HotSideCapLevel(rawValue: min(Self.unlimited.rawValue, rawValue + 1)) ?? .unlimited
    }

    var clampedMode: CoolingMode {
        switch self {
        case .tier1_low:  return .low
        case .tier2_med:  return .medium
        case .tier3_high: return .medium
        case .unlimited:  return .max
        }
    }

    var clampedFanPercent: UInt8 {
        switch self {
        case .tier1_low:  return 40
        case .tier2_med:  return 60
        case .tier3_high: return 80
        case .unlimited:  return 100
        }
    }

    func displayLabel(for profile: DeviceProfile) -> String {
        if profile.id == DeviceProfile.blackSharkMagCooler6Max.id {
            switch self {
            case .tier1_low:  return "8W"
            case .tier2_med:  return "18W"
            case .tier3_high: return "25W"
            case .unlimited:  return "40W"
            }
        }
        return "\(clampedFanPercent)%"
    }

    /// Maps an unconstrained requested cooling command into its effective power tier.
    /// Note: BR64's `nativeOverclock` preset runs at ~25W (`.tier3_high` power equivalent),
    /// so throttling from `nativeOverclock` immediately drops to `.tier2_med` (18W).
    static func effectiveLevel(mode: CoolingMode,
                               fanPercent: UInt8,
                               preferNativeOverclock: Bool) -> HotSideCapLevel? {
        guard mode.isOn && fanPercent > 0 else { return nil }
        if preferNativeOverclock {
            return .tier3_high
        }
        switch mode.zone {
        case .off:    return nil
        case .low:    return .tier1_low
        case .medium: return (fanPercent >= 75) ? .tier3_high : .tier2_med
        case .max:    return .unlimited
        }
    }
}

/// Stateful per-cooler hot-side thermal protector.
///
/// Tracks `telemetry.hotC` for coolers with a hot-side thermistor (Black Shark / Flydigi),
/// steps down the permitted cooling ceiling at `>= 56°C`, escalates faster at `>= 58°C`,
/// and steps back up one level at a time after `<= 51°C` is held for 20 seconds.
final class HotSideProtector {

    struct ClampedCommand: Equatable {
        let mode: CoolingMode
        let fanPercent: UInt8
        let preferNativeOverclock: Bool
        let wasCapped: Bool
    }

    private(set) var cap: HotSideCapLevel = .unlimited
    private(set) var latestHotC: Int? = nil

    private var lastStepDownTime: TimeInterval = 0
    private var recoverStartTime: TimeInterval = 0

    var isThrottled: Bool { cap < .unlimited }

    func reset() {
        cap = .unlimited
        latestHotC = nil
        lastStepDownTime = 0
        recoverStartTime = 0
    }

    /// Evaluates a fresh `hotC` telemetry sample against the cooler's requested cooling command.
    /// - Returns: `true` if `cap` changed and hardware should be updated immediately.
    @discardableResult
    func evaluate(hotC: Int,
                  requestedMode: CoolingMode,
                  requestedFanPercent: UInt8,
                  preferNativeOverclock: Bool,
                  now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard hotC > 0 else { return false }
        latestHotC = hotC

        let requestedLevel = HotSideCapLevel.effectiveLevel(
            mode: requestedMode,
            fanPercent: requestedFanPercent,
            preferNativeOverclock: preferNativeOverclock
        )

        // 1. Overheat zone (>= 56°C): step down immediately on first trip, then escalate if still hot.
        if hotC >= Config.Safety.hotSideThrottleTriggerC {
            recoverStartTime = 0
            guard let req = requestedLevel else { return false }
            let effectiveNow = min(req, cap)
            guard effectiveNow > .tier1_low else { return false }

            let isFirstTrip = (cap == .unlimited || lastStepDownTime == 0)
            let requiredHold = (hotC >= Config.Safety.hotSideEmergencyEscalateC)
                ? Config.Safety.hotSideEmergencyDwellSeconds
                : Config.Safety.hotSideEscalateDwellSeconds

            if isFirstTrip || (now - lastStepDownTime >= requiredHold) {
                let nextCap = effectiveNow.steppedDown
                if nextCap != cap {
                    cap = nextCap
                    lastStepDownTime = now
                    return true
                }
            }
            return false
        }

        // 2. Recovery zone (<= 51°C): lift cap one level at a time after 20s sustained cool-down.
        if hotC <= Config.Safety.hotSideThrottleRecoverC {
            guard cap < .unlimited else {
                recoverStartTime = 0
                return false
            }
            if recoverStartTime == 0 {
                recoverStartTime = now
                return false
            }
            if now - recoverStartTime >= Config.Safety.hotSideRecoverDwellSeconds {
                cap = cap.steppedUp
                if cap == .unlimited {
                    recoverStartTime = 0
                    lastStepDownTime = 0
                } else {
                    recoverStartTime = now
                }
                return true
            }
            return false
        }

        // 3. Hysteresis deadband (52..55°C): hold current cap without chattering.
        recoverStartTime = 0
        return false
    }

    /// Clamps an unconstrained desired command to the active hot-side ceiling.
    func clamp(mode: CoolingMode,
               fanPercent: UInt8,
               preferNativeOverclock: Bool) -> ClampedCommand {
        guard cap < .unlimited,
              let req = HotSideCapLevel.effectiveLevel(
                  mode: mode,
                  fanPercent: fanPercent,
                  preferNativeOverclock: preferNativeOverclock
              ),
              req > cap else {
            return ClampedCommand(mode: mode,
                                  fanPercent: fanPercent,
                                  preferNativeOverclock: preferNativeOverclock,
                                  wasCapped: false)
        }
        return ClampedCommand(mode: cap.clampedMode,
                              fanPercent: min(fanPercent, cap.clampedFanPercent),
                              preferNativeOverclock: false,
                              wasCapped: true)
    }

    /// True only when the protector is actively reducing the cooler's requested power.
    func isEffectivelyCapping(mode: CoolingMode,
                              fanPercent: UInt8,
                              preferNativeOverclock: Bool) -> Bool {
        clamp(mode: mode, fanPercent: fanPercent, preferNativeOverclock: preferNativeOverclock).wasCapped
    }
}
