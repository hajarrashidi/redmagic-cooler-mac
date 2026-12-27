import Foundation
import IOKit
import IOKit.ps

/// Snapshot of the host MacBook's internal battery state.
///
/// Desktop Macs (Mac mini, Mac Studio, iMac, Mac Pro) have no internal battery,
/// so `BatteryMonitor.read()` returns `nil` there and the menu bar omits the
/// battery indicator automatically.
struct BatteryReading: Equatable {
    /// State of charge in `0...100`.
    let percentage: Int
    /// True while the battery is actively charging.
    let isCharging: Bool
    /// True whenever an external AC power adapter is connected (even at 100% or hold).
    let isPluggedIn: Bool
    /// True when macOS reports the battery as fully charged.
    let isFullyCharged: Bool
    /// Estimated minutes remaining (to empty when discharging, to full when charging).
    let timeRemainingMinutes: Int?
    /// Live signed battery power in Watts (negative = discharging, positive = charging).
    let powerWatts: Double?
}

/// Zero-privilege macOS battery reader backed by `IOKit.ps` and `AppleSmartBattery`.
enum BatteryMonitor {

    /// Reads the internal battery state synchronously (< 0.5 ms, no subprocesses, no sudo).
    /// Returns `nil` on desktop Macs or if no present internal battery is reported.
    static func read() -> BatteryReading? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }

        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            guard (desc[kIOPSTypeKey as String] as? String) == (kIOPSInternalBatteryType as String) else {
                continue
            }
            if let present = desc[kIOPSIsPresentKey as String] as? Bool, !present {
                continue
            }

            let currentCap = desc[kIOPSCurrentCapacityKey as String] as? Int ?? 0
            let maxCap = desc[kIOPSMaxCapacityKey as String] as? Int ?? 0
            guard let percentage = computePercentage(current: currentCap, max: maxCap) else {
                continue
            }

            let isCharging = desc[kIOPSIsChargingKey as String] as? Bool ?? false
            let powerState = desc[kIOPSPowerSourceStateKey as String] as? String
            let isPluggedIn = (powerState == (kIOPSACPowerValue as String))
            let isFullyCharged = desc[kIOPSIsChargedKey as String] as? Bool ?? false

            let rawMinutes: Int?
            if isCharging {
                rawMinutes = desc[kIOPSTimeToFullChargeKey as String] as? Int
            } else if !isPluggedIn {
                rawMinutes = desc[kIOPSTimeToEmptyKey as String] as? Int
            } else {
                rawMinutes = nil
            }
            let validMinutes: Int? = {
                guard let mins = rawMinutes, mins > 0, mins <= 24 * 60 else { return nil }
                return mins
            }()

            let watts = readSmartBatteryWatts()

            return BatteryReading(
                percentage: percentage,
                isCharging: isCharging,
                isPluggedIn: isPluggedIn,
                isFullyCharged: isFullyCharged,
                timeRemainingMinutes: validMinutes,
                powerWatts: watts
            )
        }

        return nil
    }

    // ── Pure helpers (unit-tested) ───────────────────────────────────────────

    /// Computes percentage in `0...100` from `CurrentCapacity` / `MaxCapacity`.
    static func computePercentage(current: Int, max: Int) -> Int? {
        guard max > 0 else { return nil }
        let raw = (Double(current) / Double(max) * 100.0).rounded()
        return Swift.max(0, Swift.min(100, Int(raw)))
    }

    /// Interprets Apple Silicon's 64-bit two's-complement IORegistry amperage field.
    static func signedMilliAmps(from rawBits: UInt64) -> Int64 {
        Int64(bitPattern: rawBits)
    }

    /// Computes signed battery power in Watts (`mV * mA / 1e6`) with sanity filtering.
    static func computeWatts(voltageMilliVolts: Int, milliAmps: Int64) -> Double? {
        guard voltageMilliVolts > 5_000, voltageMilliVolts < 30_000 else { return nil }
        let watts = (Double(voltageMilliVolts) * Double(milliAmps)) / 1_000_000.0
        guard watts.isFinite, abs(watts) <= 250.0 else { return nil }
        return watts
    }

    /// Compact percentage string for the top menu bar (`"54%"`).
    static func formatMenuBarPercentage(_ reading: BatteryReading) -> String {
        "\(reading.percentage)%"
    }

    /// Signed wattage string (`"-10.7W"`, `"+28.4W"`, `"0.0W"`).
    static func formatWatts(_ watts: Double) -> String {
        if abs(watts) < 0.05 { return "0.0W" }
        return watts > 0
            ? String(format: "+%.1fW", watts)
            : String(format: "%.1fW", watts)
    }

    /// Compact duration string (`"2h10"`, `"45min"`).
    static func formatDuration(minutes: Int) -> String {
        if minutes >= 60 {
            return String(format: "%dh%02d", minutes / 60, minutes % 60)
        }
        return "\(minutes)min"
    }

    /// Detailed single-line summary for tooltips.
    static func formatStatusDetail(_ reading: BatteryReading) -> String {
        let stateLabel: String
        if reading.isCharging {
            stateLabel = "Carregando"
        } else if reading.isPluggedIn {
            stateLabel = (reading.isFullyCharged || reading.percentage >= 99)
                ? "Na tomada"
                : "Na tomada (pausado)"
        } else {
            stateLabel = "Descarregando"
        }

        var parts = [stateLabel]
        if let watts = reading.powerWatts, (abs(watts) >= 0.1 || !reading.isPluggedIn) {
            parts.append(formatWatts(watts))
        }
        if let mins = reading.timeRemainingMinutes {
            let suffix = reading.isCharging ? "p/ 100%" : "rest."
            parts.append("\(formatDuration(minutes: mins)) \(suffix)")
        }
        return "\(reading.percentage)% (\(parts.joined(separator: " · ")))"
    }

    /// Short suffix appended to the `Bateria` row in `StatusCardView` (e.g. `"54% · -10.7W"`).
    static func formatCompactCardSuffix(_ reading: BatteryReading) -> String {
        var parts = ["\(reading.percentage)%"]
        if reading.isCharging {
            if let watts = reading.powerWatts, watts >= 0.1 {
                parts.append("⚡\(formatWatts(watts))")
            } else {
                parts.append("⚡")
            }
        } else if let watts = reading.powerWatts, abs(watts) >= 0.1 {
            parts.append(formatWatts(watts))
        } else if reading.isPluggedIn {
            parts.append("AC")
        }
        return parts.joined(separator: " · ")
    }

    // ── IORegistry instantaneous power helper ────────────────────────────────

    private static func readSmartBatteryWatts() -> Double? {
        guard let matching = IOServiceMatching("AppleSmartBattery") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        guard let voltageObj = IORegistryEntryCreateCFProperty(
            service, "Voltage" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? NSNumber else {
            return nil
        }

        let ampObj = (IORegistryEntryCreateCFProperty(
            service, "InstantAmperage" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? NSNumber) ?? (IORegistryEntryCreateCFProperty(
            service, "Amperage" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? NSNumber)

        guard let ampObj else { return nil }

        let voltageMilliVolts = voltageObj.intValue
        let milliAmps = signedMilliAmps(from: ampObj.uint64Value)
        return computeWatts(voltageMilliVolts: voltageMilliVolts, milliAmps: milliAmps)
    }
}
