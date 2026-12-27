import Foundation

/// A unified telemetry frame from any supported cooler's notification or polling channel.
struct CoolerTelemetry: Equatable {
    /// Cold plate temperature in °C — the face against the Mac (signed integer).
    let coldC: Int

    /// Hot side temperature in °C — the fin stack the fan exhausts through.
    let hotC: Int

    /// Ambient temperature in °C (if reported by hardware, else 0).
    let ambientC: Int

    /// Fan speed in RPM (absent on some older models/firmware).
    let fanRPM: Int?

    /// Live power draw in whole Watts (reported by devices such as Black Shark 6 Max).
    let watts: Int?

    /// USB-PD input voltage/power tier reported by Black Shark 6 Max (`< 12` indicates < 30W supply).
    let inputVoltsTier: Int?

    /// Hardware-confirmed Peltier (TEC) power state read back from the cooler
    /// (REDMAGIC `0x1011`: `0x02` = ON, `0x03` = OFF). `nil` when the device does not report it.
    let tecActive: Bool?

    /// `false` when the device reports no trustworthy plate temperature (e.g. REDMAGIC 5 Pro, whose
    /// `0x1014` stays frozen at 32°C whether the TEC is cooling or off), so `coldC` must not be shown.
    let hasPlateTemperature: Bool

    init(
        coldC: Int,
        hotC: Int,
        ambientC: Int,
        fanRPM: Int?,
        watts: Int? = nil,
        inputVoltsTier: Int? = nil,
        tecActive: Bool? = nil,
        hasPlateTemperature: Bool = true
    ) {
        self.coldC = coldC
        self.hotC = hotC
        self.ambientC = ambientC
        self.fanRPM = fanRPM
        self.watts = watts
        self.inputVoltsTier = inputVoltsTier
        self.tecActive = tecActive
        self.hasPlateTemperature = hasPlateTemperature
    }
}
