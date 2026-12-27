import AppKit

/// Application lifecycle and the master control loop.
///
/// Responsibilities are split across extensions in the neighbouring files:
///
/// | File                       | Concern                                  |
/// |----------------------------|------------------------------------------|
/// | `AppDelegate.swift`        | lifecycle, state, the 1 Hz tick          |
/// | `AppDelegate+Menu.swift`   | building the menu                        |
/// | `AppDelegate+Actions.swift`| responding to user input                 |
/// | `AppDelegate+Refresh.swift`| pushing state into the UI                |
/// | `AppDelegate+BLE.swift`    | device callbacks                         |
///
/// The app is `.accessory`: no Dock icon, no main window, driven entirely from
/// the menu-bar item.
final class AppDelegate: NSObject, NSApplicationDelegate {

    // ── Collaborators ────────────────────────────────────────────────────────

    var ble: CoolerBLEManager!
    /// Standard (< 40W) Step-Ladder engine (`40°/46°/52°/58°C`).
    var autopilot: AutopilotPolicy!
    /// High-power (40W+) Step-Ladder engine (`40°/50°/60°/>70°C`).
    var highPowerAutopilot: AutopilotPolicy!
    var led: LedController!
    var updates: UpdateChecker!
    var installer: UpdateInstaller!
    var frequencyMonitor: FrequencyMonitor!

    // ── Menu ─────────────────────────────────────────────────────────────────

    var statusItem: NSStatusItem!
    var menu: NSMenu!

    /// Custom rows. Held so `refresh()` can update and show/hide them without
    /// rebuilding the menu, which would close it under the user's cursor.
    var statusCard: StatusCardView!
    var coolerPanel: CoolerPanelView!
    var targetBar: CoolerTargetBarView!
    var updateBanner: BannerView!
    var devicePicker: DevicePickerView!
    var modeSwitch: ModeSwitchView!
    var autoOptions: AutoOptionsView!
    var turboPresetPicker: TurboPresetPickerView!
    var turboStatus: TurboStatusView!
    var coolingSlider: CoolingSliderView!
    var manualTimerRow: ManualTimerView!
    var lowTecToggle: LowTecToggleView!
    var effectPicker: LedEffectPickerView!
    var breathToggle: BreathStyleToggleView!
    var colorPicker: HueSpectrumPickerView!
    var turnOffRow: MenuActionRow!
    var multiCoolerToggle: MultiCoolerToggleView!
    var menuBarBatteryToggle: MenuBarBatteryToggleView!
    var addCoolerRow: MenuActionRow!
    var changeDeviceRow: MenuActionRow!
    var turnOffQuitRow: MenuActionRow!
    var skipUpdateRow: MenuActionRow!

    /// The menu items wrapping those rows, plus the plain items whose
    /// visibility depends on state.
    var rows: MenuRows!

    // ── State ────────────────────────────────────────────────────────────────

    /// Which control loop the user has selected globally (and in `.all` target).
    var appMode: AppMode = .auto
    /// Preferred Turbo sub-mode on coolers supporting native Overclock (Black Shark 6 Max).
    var turboPreset: TurboPreset = .maxPower
    /// Which cooler(s) the menu controls currently edit (`Todos` vs individual cooler).
    var selectedTarget: ControlTarget = .all
    /// Independent per-cooler control configs keyed by peripheral UUID string.
    var coolerConfigs: [String: CoolerControlConfig] = [:]
    /// Per-cooler hot-side overheat protectors (prevents 60°C hardware OTP cutoffs).
    var hotSideProtectors: [UUID: HotSideProtector] = [:]
    /// Per-cooler manual auto-off timers in Multi-Cooler mode.
    var coolerManualTimers: [UUID: ManualTimer] = [:]
    /// Coolers whose manual timer has expired until the user acts again.
    var coolerManualTimedOut: Set<UUID> = []
    /// Last thermal auto LED color written per cooler UUID (for deduping Thermal ticks).
    var lastWrittenAutoLedColor: [UUID: RGB] = [:]
    var lastWrittenAutoLedTime: [UUID: TimeInterval] = [:]

    /// The auto-off clock for Manual. Armed whenever Manual is actually
    /// cooling; see `ManualTimer` for why Manual is the mode that needs one.
    var manualTimer = ManualTimer(timeout: .oneHour)
    /// The timer ran down and switched the cooler off, and the user has not
    /// touched anything since. Cleared by the next cooling command, so the
    /// panel says what happened exactly once.
    var manualTimedOut = false

    /// Latest thermal sample, refreshed each tick.
    var thermal = ThermalMonitor.Reading(thermalState: .nominal, dieTemperatureC: nil)
    /// Latest MacBook battery reading (nil on desktop Macs without an internal battery).
    var battery: BatteryReading?
    /// Whether to display the battery glyph and percentage beside temperature in the menu bar.
    var showMenuBarBattery: Bool = true
    /// Rolling 10-minute thermal statistics across CPU, GPU, Battery, and SSD.
    let thermalHistory = ThermalHistory()

    /// Universal Hardware Safety Governor:
    /// Tripped when Mac die temperature drops below Config.Safety.condensationCutoffC (36.0°C).
    /// Re-arms only when die temperature reaches Config.Safety.condensationRearmC (38.0°C).
    var isSafetyGovernorActive: Bool = false

    /// Latest telemetry frame from the cooler, cleared when the link drops.
    var telemetry: CoolerTelemetry?
    /// Whether the magnetic mount is seated.
    var mountAttached: Bool?

    /// Infers the cooler's physical power switch being off while still linked.
    var switchMonitor = PhysicalSwitchMonitor()
    /// When the newest telemetry frame arrived, seeded at connect so silence
    /// from a device that never reports at all is still measurable.
    var lastTelemetryAt: TimeInterval?

    /// Discovery results are being shown inside the status menu until the user
    /// explicitly chooses one. This stays true even for a single result.
    var isSelectingDevice = false
    /// Multi-Cooler mode: user clicked "Add Cooler…" while at least one cooler is already connected.
    var isAddingDevice = false

    /// True briefly after a user-initiated change, while writes are in flight.
    /// Controls are disabled meanwhile so a second command can't race the first,
    /// and the slider is left alone so it doesn't snap away from where the user
    /// dropped it before the device has caught up.
    var isSwitching = false
    private var switchingTimer: Timer?
    private var pendingLedWorkItem: DispatchWorkItem?
    private var pendingLedFollowUpWorkItem: DispatchWorkItem?

    /// An update is downloading or being swapped in. The menu locks down for
    /// the duration: the app is about to be replaced and relaunched, and a
    /// command issued into that has nowhere to land.
    var isInstallingUpdate: Bool {
        installer.state == .downloading || installer.state == .installing
    }

    /// Set when the user explicitly asks to connect, so the cooler can be
    /// commanded off once the link is up — a known-safe starting state.
    var turnOffOnConnect = false

    /// Colour the menu-bar mark was last drawn in. The image is redrawn only
    /// when this changes, so the 1 Hz refresh doesn't churn the menu bar.
    var menuBarIconColor: NSColor?
    /// Cached battery glyph and last rendered menu-bar title key to avoid 1 Hz churn.
    var menuBarBatteryCacheKey: MenuBarBatteryGlyph.CacheKey?
    var menuBarBatteryImage: NSImage?
    var lastMenuBarTitleKey: String?

    private var tickTimer: Timer?
    private var tickCount = 0

    /// Guards against `applicationShouldTerminate` running its teardown twice.
    private var isTerminating = false
    /// Set while the Mac sleeps / shuts down or the app quits: the tick stops driving the coolers.
    var isPoweringDown = false
    // ── Launch ───────────────────────────────────────────────────────────────

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // Deliberately no appearance override. The app used to pin itself to
        // Aqua on the grounds that its heat colours read best on white — but
        // the menu's own chrome is not the app's to pin, and follows the
        // system. On a dark desktop that left light-mode content on a dark
        // menu: black labels on near-black. Every colour the menu draws is
        // either a system colour or drawn from one, so following the system is
        // both correct and the only self-consistent option.

        // Hand the Bluetooth link over from any previous instance before doing
        // anything else — the cooler allows only one connection, so until the
        // old process exits this one cannot connect at all.
        SingleInstance.terminateOthersAndWait()

        loadSettings()

        frequencyMonitor = FrequencyMonitor.shared
        ble = CoolerBLEManager()
        ble.delegate = self
        led = LedController(ble: ble)
        sampleThermal()
        sampleBattery()
        evaluateSafetyGovernor(reapplyOnClear: false)

        // Built before the menu, which wires a banner straight to them. A
        // noticed release starts installing at once — the banner narrates the
        // download and install, and the app relaunches itself when they land.
        updates = UpdateChecker()
        installer = UpdateInstaller()
        installer.onChange = { [weak self] in self?.refresh() }
        // Noticing a release only surfaces the banner. Installing it swaps the
        // running app and relaunches it, which is not something to do to
        // someone mid-session without asking — see `installUpdateNow`.
        updates.onChange = { [weak self] in self?.refresh() }

        buildStatusItem()
        buildMenu()

        let timer = Timer(timeInterval: Config.Timing.poll, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(macWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(macDidWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(macWillPowerOff),
            name: NSWorkspace.willPowerOffNotification,
            object: nil
        )

        EventLogger.record("app start — mode=\(appMode.rawValue) ladder=40/46/52/58°C (40W+: 40/50/60/>70°C) safety=<36°C")
        refresh()

        // The friendly Mac name needs system_profiler, which is far too slow to
        // block launch on; refresh the menu once it lands.
        SystemInfo.resolveModelName { [weak self] _ in self?.refresh() }

        // Every launch, deliberately unthrottled: opening the app is exactly
        // when a user wants to be brought current. One request per launch is
        // nothing against GitHub's unauthenticated budget, and it still stamps
        // the clock, so the periodic check below stays a day behind it.
        updates.check()

        if ble.hasKnownDevice {
            EventLogger.record("auto-connecting to preferred cooler on launch")
            ble.startScanning()
        }

        writeProbeSnapshot()
    }

    private func loadSettings() {
        let defaults = UserDefaults.standard
        appMode = AppMode(persisted: defaults.string(forKey: Config.Key.appMode))
        turboPreset = TurboPreset(persisted: defaults.string(forKey: Config.Key.turboPreset))
        showMenuBarBattery = (defaults.object(forKey: Config.Key.showMenuBarBattery) as? Bool) ?? true
        coolerConfigs = CoolerConfigStore.loadAll(defaults: defaults)
        manualTimer = ManualTimer(timeout: ManualTimer.Timeout(
            persisted: defaults.object(forKey: Config.Key.manualTimeout) as? Int))

        let engageC: Double
        if let saved = defaults.object(forKey: Config.Key.engageC) as? Double {
            engageC = saved
        } else if defaults.string(forKey: Config.Key.legacyAutoProfile) == "custom",
                  let legacy = defaults.object(forKey: Config.Key.legacyCustomEngageC) as? Double {
            // Preserve an actively selected Custom threshold. A legacy
            // Standard user gets the new threshold slider's default instead
            // of inheriting a previously hidden Custom value.
            engageC = legacy
        } else {
            engageC = Config.Autopilot.engageDefaultC
        }

        let shutoffC: Double
        if let saved = defaults.object(forKey: Config.Key.shutoffC) as? Double {
            shutoffC = saved
        } else {
            shutoffC = Config.Autopilot.shutoffDefaultC
        }

        let minFan: UInt8
        if let saved = defaults.object(forKey: Config.Key.smartMaxMinFan) as? Int {
            minFan = UInt8(clamping: saved)
        } else {
            minFan = Config.Autopilot.smartMaxMinFanDefault
        }

        autopilot = AutopilotPolicy(curve: .standard, engageC: engageC, shutoffC: shutoffC, minFanPercent: minFan)
        highPowerAutopilot = AutopilotPolicy(curve: .highPower40W, engageC: engageC, shutoffC: shutoffC, minFanPercent: minFan)
        if let savedProfile = defaults.string(forKey: "AutoProfile") {
            let resolved: AutoProfile?
            if let p = AutoProfile(rawValue: savedProfile) {
                resolved = p
            } else if savedProfile == "Max Inteligente" || savedProfile == "maxIntel" {
                resolved = .smartMax
            } else if savedProfile == "Equilibrado" {
                resolved = .balanced
            } else {
                resolved = nil
            }
            if let resolved {
                autopilot.setProfile(resolved)
                highPowerAutopilot.setProfile(resolved)
            }
        }
        defaults.set(autopilot.engageC, forKey: Config.Key.engageC)
        defaults.set(autopilot.shutoffC, forKey: Config.Key.shutoffC)
        defaults.set(Int(autopilot.minFanPercent), forKey: Config.Key.smartMaxMinFan)
    }

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.imagePosition = .imageOnly
    }

    // ── Tick ─────────────────────────────────────────────────────────────────

    /// Reads all hardware thermal sensors and appends the reading to the 10-minute rolling window,
    /// and samples active CPU/GPU hardware clock frequencies via IOReport.
    func sampleThermal() {
        thermal = ThermalMonitor.read()
        thermalHistory.record(thermal)
        frequencyMonitor?.sample()
    }

    /// Reads the host MacBook's battery charge, charging state, and live wattage.
    func sampleBattery() {
        battery = BatteryMonitor.read()
    }

    /// The master loop, once a second: sample temperature, run the autopilot,
    /// re-assert device state, refresh the UI, and refresh developer probe data.
    private func tick() {
        tickCount += 1

        handlePendingProbeCommand()
        sampleThermal()
        if tickCount.isMultiple(of: Config.Timing.batteryEveryTicks) {
            sampleBattery()
        }
        updateSwitchMonitor()
        // Mac going to sleep / shutting down / app quitting: keep every cooler fully dark and
        // idle — no autopilot, LED repaint or heartbeat may wake it back up meanwhile.
        if isPoweringDown {
            refresh()
            return
        }
        expireManualTimerIfDue()
        evaluateSafetyGovernor()
        evaluateHotSideProtectors()

        if !isSafetyGovernorActive {
            if anyConnectedCoolerInAuto(), tickCount.isMultiple(of: Config.Timing.autopilotEveryTicks) {
                runAutopilot()
            }
        }
        if pendingLedWorkItem == nil {
            updateThermalLedsIfNeeded()
        }

        // The cooler occasionally drops a write, so re-assert periodically —
        // cheap insurance against the UI and the hardware silently diverging.
        if ble.isConnected, tickCount.isMultiple(of: Config.Timing.heartbeatEveryTicks) {
            if !isSafetyGovernorActive {
                ble.reassertCurrentSettings()
                reapplyAllLeds()
            } else if ble.anyCoolerOn {
                ble.apply(mode: .off, fanPercent: 0)
            }
        }

        // Only so an app left running for days still notices a release; the
        // once-a-day throttle lives in UpdateChecker.
        if tickCount.isMultiple(of: Config.Timing.updateCheckEveryTicks) {
            updates.checkIfDue()
        }

        refresh()
        writeProbeSnapshot()
    }

    /// Evaluates the universal condensation safety barrier across ALL modes.
    /// Trips at < 36.0°C and re-arms at >= 38.0°C.
    private func evaluateSafetyGovernor(reapplyOnClear: Bool = true) {
        guard let dieC = thermal.dieTemperatureC else { return }

        if !isSafetyGovernorActive {
            if dieC < Config.Safety.condensationCutoffC {
                isSafetyGovernorActive = true
                EventLogger.record("🛡️ Safety Governor tripped: die temp \(String(format: "%.1f", dieC))°C < \(Config.Safety.condensationCutoffC)°C — forcing Standby across \(appMode.rawValue) mode to prevent condensation")
                if ble != nil && ble.isConnected {
                    ble.apply(mode: .off, fanPercent: 0)
                }
            }
        } else {
            // Already active: check re-arm threshold
            if dieC >= Config.Safety.condensationRearmC {
                isSafetyGovernorActive = false
                EventLogger.record("🛡️ Safety Governor cleared: die temp \(String(format: "%.1f", dieC))°C >= \(Config.Safety.condensationRearmC)°C — re-arming \(appMode.rawValue) mode")
                if reapplyOnClear {
                    reapplyActiveMode()
                }
            } else {
                // Ensure every cooler remains off while governor is active
                if ble != nil && ble.isConnected && ble.anyCoolerOn {
                    ble.apply(mode: .off, fanPercent: 0)
                }
            }
        }
    }

    // ── Per-cooler config & routing helpers ──────────────────────────────────

    func defaultGlobalConfig() -> CoolerControlConfig {
        let savedStep = (UserDefaults.standard.object(forKey: Config.Key.manualStep) as? Int)
            ?? CoolingSliderView.defaultStep
        return CoolerControlConfig(
            appMode: appMode,
            turboPreset: turboPreset,
            manualStep: savedStep,
            manualTimeout: manualTimer.timeout,
            ledEffect: led.effect,
            breathStyle: led.breathStyle,
            ledHue: led.hue
        )
    }

    func configForCooler(id: UUID) -> CoolerControlConfig {
        let key = id.uuidString
        if let existing = coolerConfigs[key] {
            return existing
        }
        let seeded = defaultGlobalConfig()
        coolerConfigs[key] = seeded
        CoolerConfigStore.saveAll(coolerConfigs)
        return seeded
    }

    func updateConfig(for id: UUID, _ mutate: (inout CoolerControlConfig) -> Void) {
        var cfg = configForCooler(id: id)
        mutate(&cfg)
        coolerConfigs[id.uuidString] = cfg
        CoolerConfigStore.saveAll(coolerConfigs)
    }

    func manualTimerForCooler(id: UUID) -> ManualTimer {
        if let existing = coolerManualTimers[id] {
            return existing
        }
        let cfg = configForCooler(id: id)
        let created = ManualTimer(timeout: cfg.manualTimeout)
        coolerManualTimers[id] = created
        return created
    }

    func updateManualTimer(for id: UUID, _ mutate: (inout ManualTimer) -> Void) {
        var timer = manualTimerForCooler(id: id)
        mutate(&timer)
        coolerManualTimers[id] = timer
    }

    func resolvedTargetIDs() -> [UUID] {
        if case .single(let id) = selectedTarget, ble.coolerInfo(id: id)?.isConnected == true {
            return [id]
        }
        return ble.connectedCoolers.map(\.id)
    }

    func displayedControlConfig() -> CoolerControlConfig {
        if case .single(let id) = selectedTarget, ble.coolerInfo(id: id)?.isConnected == true {
            return configForCooler(id: id)
        }
        if let first = ble.connectedCoolers.first, ble.connectedCount == 1 {
            return configForCooler(id: first.id)
        }
        return defaultGlobalConfig()
    }

    func anyConnectedCoolerInAuto() -> Bool {
        guard ble != nil else { return appMode == .auto }
        let connected = ble.connectedCoolers
        if connected.isEmpty { return appMode == .auto }
        return connected.contains { configForCooler(id: $0.id).appMode == .auto }
    }

    func pushLedForCooler(id: UUID, force: Bool = false) {
        guard ble != nil, let info = ble.coolerInfo(id: id), info.isConnected else { return }
        let cfg = configForCooler(id: id)
        switch cfg.ledEffect {
        case .off:
            lastWrittenAutoLedColor[id] = nil
            lastWrittenAutoLedTime[id] = nil
            ble.setLightForCooler(id: id, effect: LedEffect.DeviceEffect.off.rawValue, color: .black)
        case .colorful, .coolerAuto:
            // `.coolerAuto` = REDMAGIC native "Automático" (0x01): the cooler colours itself from
            // its own 0x1014 temperature. Other brands have no native auto, so they get Rainbow.
            lastWrittenAutoLedColor[id] = nil
            lastWrittenAutoLedTime[id] = nil
            ble.setLightForCooler(id: id, effect: LedEffect.DeviceEffect.rainbow.rawValue, color: .black)
        case .breath:
            lastWrittenAutoLedColor[id] = nil
            lastWrittenAutoLedTime[id] = nil
            if cfg.breathStyle == .colorful {
                ble.setLightForCooler(id: id, effect: LedEffect.DeviceEffect.colorfulBreath.rawValue, color: .black)
            } else {
                ble.setLightForCooler(id: id, effect: LedEffect.DeviceEffect.monochromeBreath.rawValue, color: cfg.pickedColor)
            }
        case .stroke:
            lastWrittenAutoLedColor[id] = nil
            lastWrittenAutoLedTime[id] = nil
            ble.setLightForCooler(id: id, effect: LedEffect.DeviceEffect.steady.rawValue, color: cfg.pickedColor)
        case .auto:
            let color = autopilot.heatColor(for: thermal.dieTemperatureC)
            let now = Date().timeIntervalSince1970
            let isRedMagicFlashLed = (info.profile.brand == "REDMAGIC")
            if !force {
                if isRedMagicFlashLed {
                    let elapsed = now - (lastWrittenAutoLedTime[id] ?? 0)
                    if RedMagicDriver.shouldSkipFiveProThermalUpdate(previous: lastWrittenAutoLedColor[id],
                                                                     next: color,
                                                                     elapsed: elapsed) {
                        return
                    }
                } else if lastWrittenAutoLedColor[id] == color {
                    return
                }
            }
            lastWrittenAutoLedColor[id] = color
            lastWrittenAutoLedTime[id] = now
            let tag = CoolerConfigStore.shortModelName(for: info.profile)
            EventLogger.record("LedController [\(tag)] — updateAutoColor: die=\(thermal.dieTemperatureC.map { String(format: "%.1f°C", $0) } ?? "nil"), color=RGB(\(color.r),\(color.g),\(color.b))")
            ble.setLightForCooler(id: id, effect: LedEffect.DeviceEffect.steady.rawValue, color: color)
        }
    }

    func updateThermalLedsIfNeeded() {
        guard ble != nil, ble.isConnected else { return }
        for cooler in ble.connectedCoolers {
            if configForCooler(id: cooler.id).ledEffect == .auto {
                pushLedForCooler(id: cooler.id, force: false)
            }
        }
    }

    func reapplyAllLeds() {
        guard ble != nil, ble.isConnected else { return }
        for cooler in ble.connectedCoolers {
            lastWrittenAutoLedColor[cooler.id] = nil
            lastWrittenAutoLedTime[cooler.id] = nil
            pushLedForCooler(id: cooler.id, force: true)
        }
    }

    func autopilotPolicy(for curve: StepLadderCurve) -> AutopilotPolicy {
        curve == .highPower40W ? highPowerAutopilot : autopilot
    }

    func autopilotPolicy(for profile: DeviceProfile?) -> AutopilotPolicy {
        autopilotPolicy(for: StepLadderCurve.forProfile(profile))
    }

    func resetAllAutopilotsStandby(isStandby: Bool = true) {
        autopilot.resetStandby(isStandby: isStandby)
        highPowerAutopilot.resetStandby(isStandby: isStandby)
    }

    func hotSideProtector(for id: UUID) -> HotSideProtector {
        if let existing = hotSideProtectors[id] {
            return existing
        }
        let created = HotSideProtector()
        hotSideProtectors[id] = created
        return created
    }

    func desiredUnconstrainedCommand(for id: UUID) -> (mode: CoolingMode, fanPercent: UInt8, preferNativeOverclock: Bool) {
        guard ble != nil, let info = ble.coolerInfo(id: id), info.isConnected, !isSafetyGovernorActive else {
            return (.off, 0, false)
        }
        let cfg = configForCooler(id: id)
        switch cfg.appMode {
        case .auto:
            let tier = autopilotPolicy(for: info.profile).currentTier
            return (tier.mode, tier.fanPercent, false)
        case .manual:
            let step = CoolingSliderView.steps[cfg.manualStep.clamped(to: CoolingSliderView.indexRange)]
            if step.mode.isOn && !coolerManualTimedOut.contains(id) {
                return (step.mode, step.fanPercent, false)
            }
            return (.off, 0, false)
        case .turbo:
            return (.max, 100, cfg.turboPreset == .nativeOverclock)
        }
    }

    /// Applies a cooling command to a cooler after enforcing its active hot-side overheat cap.
    @discardableResult
    func applyClampedCooling(to id: UUID,
                             mode: CoolingMode,
                             fanPercent: UInt8,
                             preferNativeOverclock: Bool,
                             force: Bool = false) -> Bool {
        guard ble != nil, let info = ble.coolerInfo(id: id), info.isConnected else { return false }
        if isSafetyGovernorActive || !mode.isOn {
            ble.setPreferNativeOverclock(false, forCoolerId: id)
            if force || info.mode != .off || info.fanPercent != 0 {
                ble.applyToCooler(id: id, mode: .off, fanPercent: 0)
                return true
            }
            return false
        }
        let clamped = hotSideProtector(for: id).clamp(mode: mode,
                                                      fanPercent: fanPercent,
                                                      preferNativeOverclock: preferNativeOverclock)
        ble.setPreferNativeOverclock(clamped.preferNativeOverclock, forCoolerId: id)
        if force || info.mode != clamped.mode || info.fanPercent != clamped.fanPercent {
            ble.applyToCooler(id: id, mode: clamped.mode, fanPercent: clamped.fanPercent)
            return true
        }
        return false
    }

    /// Evaluates hot-side heatsink temperature (`hotC`) across all connected coolers.
    /// Steps power down (`40W → 25W → 18W → 8W`) starting at `hotC >= 56°C` to prevent
    /// hardware OTP shutdowns at 60°C, and steps back up after `<= 51°C` for 20s.
    func evaluateHotSideProtectors(now: TimeInterval = Date().timeIntervalSince1970) {
        guard ble != nil else { return }
        let activeIDs = Set(ble.connectedCoolers.map(\.id))
        for staleID in hotSideProtectors.keys where !activeIDs.contains(staleID) {
            hotSideProtectors.removeValue(forKey: staleID)
        }
        guard ble.isConnected, !isSafetyGovernorActive else { return }

        var anyChanged = false
        for cooler in ble.connectedCoolers {
            guard let hotC = cooler.telemetry?.hotC, hotC > 0 else { continue }
            let desired = desiredUnconstrainedCommand(for: cooler.id)
            let protector = hotSideProtector(for: cooler.id)
            let previousCap = protector.cap
            let capChanged = protector.evaluate(hotC: hotC,
                                                requestedMode: desired.mode,
                                                requestedFanPercent: desired.fanPercent,
                                                preferNativeOverclock: desired.preferNativeOverclock,
                                                now: now)
            if capChanged {
                let tag = CoolerConfigStore.shortModelName(for: cooler.profile)
                let capLabel = protector.cap.displayLabel(for: cooler.profile)
                if protector.cap < previousCap {
                    EventLogger.record("🔥 Hot-Side Protection [\(tag)]: hot=\(hotC)°C >= \(Config.Safety.hotSideThrottleTriggerC)°C → reduzindo teto para \(capLabel) (evita corte 60°C)")
                } else if protector.cap == .unlimited {
                    EventLogger.record("✅ Hot-Side Protection [\(tag)]: hot=\(hotC)°C <= \(Config.Safety.hotSideThrottleRecoverC)°C → proteção liberada (100%)")
                } else {
                    EventLogger.record("↗️ Hot-Side Protection [\(tag)]: hot=\(hotC)°C <= \(Config.Safety.hotSideThrottleRecoverC)°C → elevando teto para \(capLabel)")
                }
                if applyClampedCooling(to: cooler.id,
                                       mode: desired.mode,
                                       fanPercent: desired.fanPercent,
                                       preferNativeOverclock: desired.preferNativeOverclock,
                                       force: true) {
                    anyChanged = true
                }
            }
        }
        if anyChanged {
            scheduleLedReassertion()
        }
    }

    func applyHardwareForCooler(id: UUID, force: Bool = false) {
        guard ble != nil, let info = ble.coolerInfo(id: id), info.isConnected else { return }
        if isSafetyGovernorActive {
            ble.applyToCooler(id: id, mode: .off, fanPercent: 0)
            return
        }
        let cfg = configForCooler(id: id)
        switch cfg.appMode {
        case .auto:
            let policy = autopilotPolicy(for: info.profile)
            let decision = policy.evaluate(thermalState: thermal.thermalState,
                                           dieC: thermal.dieTemperatureC,
                                           now: Date().timeIntervalSince1970)
            let tier = decision.tier
            applyClampedCooling(to: id,
                                mode: tier.mode,
                                fanPercent: tier.fanPercent,
                                preferNativeOverclock: false,
                                force: force)
        case .manual:
            let step = CoolingSliderView.steps[cfg.manualStep.clamped(to: CoolingSliderView.indexRange)]
            if step.mode.isOn && !coolerManualTimedOut.contains(id) {
                updateManualTimer(for: id) { timer in
                    if timer.deadline == nil && timer.timeout != .unlimited {
                        timer.start()
                    }
                }
                applyClampedCooling(to: id,
                                    mode: step.mode,
                                    fanPercent: step.fanPercent,
                                    preferNativeOverclock: false,
                                    force: force)
            } else {
                applyClampedCooling(to: id, mode: .off, fanPercent: 0, preferNativeOverclock: false, force: force)
            }
        case .turbo:
            applyClampedCooling(to: id,
                                mode: .max,
                                fanPercent: 100,
                                preferNativeOverclock: cfg.turboPreset == .nativeOverclock,
                                force: force)
        }
    }

    /// Re-applies active mode settings across all connected coolers when safety governor disengages.
    func reapplyActiveMode() {
        guard !isSafetyGovernorActive else { return }
        if anyConnectedCoolerInAuto() {
            resetAllAutopilotsStandby(isStandby: true)
        }
        syncHardwareToActiveMode(force: true)
    }

    /// Synchronizes every connected cooler's hardware state with its own `CoolerControlConfig`
    /// (on connect, reconnect, wake from sleep, or Safety Governor re-arm).
    func syncHardwareToActiveMode(force: Bool = false) {
        guard ble != nil, ble.isConnected else { return }
        expireManualTimerIfDue()
        let wasSafetyActive = isSafetyGovernorActive
        evaluateSafetyGovernor(reapplyOnClear: false)
        if wasSafetyActive && !isSafetyGovernorActive && anyConnectedCoolerInAuto() {
            resetAllAutopilotsStandby(isStandby: true)
        }

        if isSafetyGovernorActive {
            ble.apply(mode: .off, fanPercent: 0)
            scheduleLedReassertion()
            return
        }

        var ranAuto = false
        for cooler in ble.connectedCoolers {
            let cfg = configForCooler(id: cooler.id)
            if cfg.appMode == .auto {
                ranAuto = true
            } else {
                applyHardwareForCooler(id: cooler.id, force: force)
            }
        }
        if ranAuto {
            runAutopilot(force: force)
        } else {
            scheduleLedReassertion()
        }
    }

    /// Evaluates each active Step-Ladder curve (`< 40W` standard and `40W+` quiet curve)
    /// once per tick and applies its decision to every connected cooler in `.auto` on that curve.
    func runAutopilot(force: Bool = false) {
        guard ble != nil, ble.isConnected, !isSafetyGovernorActive else { return }
        let autoCoolers = ble.connectedCoolers.filter { configForCooler(id: $0.id).appMode == .auto }
        guard !autoCoolers.isEmpty else { return }

        let now = Date().timeIntervalSince1970
        var decisionsByCurve: [StepLadderCurve: AutopilotPolicy.Decision] = [:]
        var anyChanged = false

        for cooler in autoCoolers {
            let curve = StepLadderCurve.forProfile(cooler.profile)
            let decision: AutopilotPolicy.Decision
            if let cached = decisionsByCurve[curve] {
                decision = cached
            } else {
                let evaluated = autopilotPolicy(for: curve).evaluate(
                    thermalState: thermal.thermalState,
                    dieC: thermal.dieTemperatureC,
                    now: now
                )
                decisionsByCurve[curve] = evaluated
                decision = evaluated
            }
            let tier = decision.tier
            if applyClampedCooling(to: cooler.id,
                                   mode: tier.mode,
                                   fanPercent: tier.fanPercent,
                                   preferNativeOverclock: false,
                                   force: force) {
                anyChanged = true
                let curveTag = (curve == .highPower40W) ? " [40W+]" : ""
                let modelTag = CoolerConfigStore.shortModelName(for: cooler.profile)
                let clamped = hotSideProtector(for: cooler.id).clamp(mode: tier.mode,
                                                                     fanPercent: tier.fanPercent,
                                                                     preferNativeOverclock: false)
                let hotNote = clamped.wasCapped
                    ? " [hot-cap \(hotSideProtector(for: cooler.id).cap.displayLabel(for: cooler.profile))]"
                    : ""
                EventLogger.record("\(decision.reason)\(curveTag)  → \(modelTag) \(tier.label), fan \(clamped.fanPercent)%\(hotNote)")
            }
        }
        guard anyChanged else { return }
        scheduleLedReassertion()
    }

    // ── Switching lockout ────────────────────────────────────────────────────

    /// Disables the controls for a moment after a change, then refreshes.
    /// Returns `false` if a change is already in flight, in which case the
    /// caller should do nothing.
    @discardableResult
    func beginSwitching() -> Bool {
        guard !isSwitching else { return false }
        isSwitching = true

        switchingTimer?.invalidate()
        let timer = Timer(timeInterval: Config.Timing.switchLockout, repeats: false) {
            [weak self] _ in
            self?.isSwitching = false
            self?.refresh()
        }
        // .common so the countdown continues while the menu tracks the mouse.
        RunLoop.main.add(timer, forMode: .common)
        switchingTimer = timer

        refresh()
        return true
    }

    /// Invalidates LED cache and schedules a clean re-assertion after BLE mode/fan writes settle.
    /// This cures hardware firmware resets that revert the LED to default red on mode switches.
    func scheduleLedReassertion(delay: TimeInterval = 0.50) {
        pendingLedWorkItem?.cancel()
        pendingLedFollowUpWorkItem?.cancel()
        led.invalidateCache()
        lastWrittenAutoLedColor.removeAll()
        lastWrittenAutoLedTime.removeAll()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reapplyAllLeds()
            self.pendingLedWorkItem = nil
        }
        pendingLedWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)

        let followUp = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingLedFollowUpWorkItem = nil
            if self.ble.isConnected && self.pendingLedWorkItem == nil {
                self.reapplyAllLeds()
            }
        }
        pendingLedFollowUpWorkItem = followUp
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.70, execute: followUp)
    }

    // ── Sleep / Wake Lifecycle ───────────────────────────────────────────────

    /// Puts every connected cooler in its most "off" state reachable over BLE:
    /// TEC off (REDMAGIC `0x1011 = 03` + fan 0; Black Shark desk mode `05 07 00 00 01`)
    /// and LEDs off (REDMAGIC `06 00 00 00`; Black Shark lighting mode `05 01 00 00 03`).
    ///
    /// Black Shark 6 Max / 5 Pro have no BLE fan-off command (BlackSharkLib: "fan is not
    /// separately settable"), so their fan keeps idling (~3200 RPM, 2 W) until the cooler's
    /// own power button is held or it is unplugged. The LED write is spaced 80 ms behind the
    /// cooling write so both land on BR64 before macOS tears the process down.
    func powerDownAllCoolers(reason: String) {
        isPoweringDown = true
        pendingLedWorkItem?.cancel()
        pendingLedWorkItem = nil
        pendingLedFollowUpWorkItem?.cancel()
        pendingLedFollowUpWorkItem = nil
        guard ble != nil, ble.isConnected else { return }
        EventLogger.record("power-down (\(reason)) — TEC off + LEDs off on all coolers")
        ble.apply(mode: .off, fanPercent: 0)
        DispatchQueue.main.asyncAfter(deadline: .now() + Config.BLE.powerDownLedDelay) { [weak self] in
            guard let self, self.ble.isConnected else { return }
            self.ble.setLight(effect: LedEffect.DeviceEffect.off.rawValue, color: .black)
        }
    }

    @objc private func macWillSleep() {
        EventLogger.record("system will sleep — turning cooler off")
        powerDownAllCoolers(reason: "sleep")
    }

    @objc private func macDidWake() {
        EventLogger.record("system did wake — restoring active cooling mode (\(appMode.rawValue))")
        isPoweringDown = false
        ThermalMonitor.invalidateCache()
        sampleThermal()
        sampleBattery()
        ble.resumeAfterWake()
        syncHardwareToActiveMode(force: true)
        scheduleLedReassertion()
        refresh()
    }

    @objc private func macWillPowerOff(_ notification: Notification) {
        EventLogger.record("system shutting down / power off — turning cooler off")
        powerDownAllCoolers(reason: "shutdown")
    }

    // ── Termination ──────────────────────────────────────────────────────────

    /// Holds termination open until the Bluetooth link is fully torn down.
    ///
    /// A clean disconnect makes CoreBluetooth send the link-layer terminate, so
    /// the cooler frees its single connection slot immediately. Skip it and the
    /// device keeps believing we're connected until its supervision timeout —
    /// which blocks the next launch.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateNow }
        isTerminating = true

        guard ble != nil, ble.hasActiveLink else {
            EventLogger.record("app stop")
            return .terminateNow
        }

        EventLogger.record("app stopping — turning cooler off and disconnecting")

        // Leave the hardware in a safe state: manual mode must not keep the
        // cooler running after the app that controls it is gone. TEC off and
        // LEDs off, spaced so every write lands before the link is dropped.
        powerDownAllCoolers(reason: "app quit")

        var replied = false
        let finish = {
            guard !replied else { return }
            replied = true
            EventLogger.record("app stop")
            NSApp.reply(toApplicationShouldTerminate: true)
        }

        // Reply once the disconnect actually completes…
        ble.onDisconnect = finish
        // …having given the off-writes time to flush first.
        DispatchQueue.main.asyncAfter(deadline: .now() + Config.BLE.disconnectFlushDelay) {
            [weak self] in
            self?.ble.disconnect()
        }
        // Backstop, so quitting can never hang on a callback that never arrives.
        DispatchQueue.main.asyncAfter(deadline: .now() + Config.Timing.terminationDeadline,
                                      execute: finish)

        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanUpProbeFiles()
    }
}
