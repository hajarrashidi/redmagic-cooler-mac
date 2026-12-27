import AppKit

/// User-initiated changes, from menu items and the custom control rows.
///
/// Every action that writes to the cooler funnels through `beginSwitching()`
/// first, which both rejects a second change while one is in flight and
/// disables the controls until the device has caught up.
extension AppDelegate {

    // ── Cooling ──────────────────────────────────────────────────────────────

    func selectControlTarget(_ target: ControlTarget) {
        selectedTarget = target
        refresh()
    }

    func selectMode(_ mode: AppMode) {
        guard beginSwitching() else { return }
        let targets = resolvedTargetIDs()
        let isBroadcast = (selectedTarget == .all || ble.connectedCount <= 1)

        if isBroadcast {
            setAppMode(mode)
        }

        switch mode {
        case .auto:
            EventLogger.record("switch → auto (Step-Ladder) [target=\(isBroadcast ? "all" : "single")]")
            if isBroadcast {
                manualTimer.stop()
                manualTimedOut = false
            }
            let targetCurves = Set(targets.compactMap { id -> StepLadderCurve? in
                guard let info = ble.coolerInfo(id: id) else { return nil }
                return StepLadderCurve.forProfile(info.profile)
            })
            let curvesToCheck: Set<StepLadderCurve> = targetCurves.isEmpty ? [.standard, .highPower40W] : targetCurves
            let activeOtherCurves = Set(ble.connectedCoolers.compactMap { cooler -> StepLadderCurve? in
                guard !targets.contains(cooler.id),
                      configForCooler(id: cooler.id).appMode == .auto else { return nil }
                return StepLadderCurve.forProfile(cooler.profile)
            })
            for id in targets {
                updateManualTimer(for: id) { $0.stop() }
                coolerManualTimedOut.remove(id)
                updateConfig(for: id) { $0.appMode = .auto }
                ble.setPreferNativeOverclock(false, forCoolerId: id)
            }
            for curve in curvesToCheck where !activeOtherCurves.contains(curve) {
                autopilotPolicy(for: curve).resetStandby(isStandby: true)
            }
            if !isSafetyGovernorActive {
                runAutopilot(force: true)
            }
            scheduleLedReassertion()

        case .manual:
            if isBroadcast {
                manualTimedOut = false
            }
            var step = displayedControlConfig().manualStep
            if step <= 0 { step = CoolingSliderView.defaultStep }
            EventLogger.record("switch → manual [target=\(isBroadcast ? "all" : "single")]")
            applyManualStep(step, alreadySwitching: true)
            scheduleLedReassertion()

        case .turbo:
            if isBroadcast {
                manualTimer.stop()
                manualTimedOut = false
            }
            EventLogger.record("switch → turbo (100% boost) [target=\(isBroadcast ? "all" : "single")]")
            for id in targets {
                updateManualTimer(for: id) { $0.stop() }
                coolerManualTimedOut.remove(id)
                updateConfig(for: id) { $0.appMode = .turbo }
                let useNativeOC = (configForCooler(id: id).turboPreset == .nativeOverclock)
                if !isSafetyGovernorActive {
                    applyClampedCooling(to: id, mode: .max, fanPercent: 100, preferNativeOverclock: useNativeOC, force: true)
                } else {
                    applyClampedCooling(to: id, mode: .off, fanPercent: 0, preferNativeOverclock: false, force: true)
                }
            }
            scheduleLedReassertion()
        }
        refresh()
    }

    func selectTurboPreset(_ preset: TurboPreset) {
        guard beginSwitching() else { return }
        let targets = resolvedTargetIDs()
        let isBroadcast = (selectedTarget == .all || ble.connectedCount <= 1)

        if isBroadcast {
            setTurboPreset(preset)
        }

        for id in targets {
            updateConfig(for: id) { $0.turboPreset = preset }
            if configForCooler(id: id).appMode == .turbo {
                if !isSafetyGovernorActive {
                    applyClampedCooling(to: id,
                                        mode: .max,
                                        fanPercent: 100,
                                        preferNativeOverclock: preset == .nativeOverclock,
                                        force: true)
                } else {
                    applyClampedCooling(to: id, mode: .off, fanPercent: 0, preferNativeOverclock: false, force: true)
                }
            }
        }
        EventLogger.record("turbo preset → \(preset.rawValue) [target=\(isBroadcast ? "all" : "single")]")
        scheduleLedReassertion()
        refresh()
    }

    /// Fires continuously while the engage slider moves, so it deliberately
    /// skips the switching lockout — the autopilot simply re-evaluates against
    /// the new threshold on each change.
    func setAutoProfile(_ profile: AutoProfile) {
        autopilot.setProfile(profile)
        highPowerAutopilot.setProfile(profile)
        UserDefaults.standard.set(profile.rawValue, forKey: "AutoProfile")
        EventLogger.record("auto profile → \(profile.rawValue)")
        if anyConnectedCoolerInAuto() { runAutopilot() }
        refresh()
    }

    private static var settingsSaveTimer: Timer?

    func setEngage(_ celsius: Double) {
        autopilot.setEngage(celsius)
        highPowerAutopilot.setEngage(celsius)
        EventLogger.record("autopilot engage → \(Int(round(autopilot.engageC)))°C")
        if anyConnectedCoolerInAuto() { runAutopilot() }
        refreshCards(connected: ble.isConnected)
        refreshStatusItemButton()
        debounceSettingsSave()
    }

    func setShutoff(_ celsius: Double) {
        autopilot.setShutoff(celsius)
        highPowerAutopilot.setShutoff(celsius)
        EventLogger.record("autopilot shutoff → \(Int(round(autopilot.shutoffC)))°C")
        if anyConnectedCoolerInAuto() { runAutopilot() }
        refreshCards(connected: ble.isConnected)
        debounceSettingsSave()
    }

    private func debounceSettingsSave() {
        Self.settingsSaveTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: false) { [weak self] _ in
            guard let self else { return }
            UserDefaults.standard.set(self.autopilot.engageC, forKey: Config.Key.engageC)
            UserDefaults.standard.set(self.autopilot.shutoffC, forKey: Config.Key.shutoffC)
        }
        RunLoop.main.add(timer, forMode: .common)
        Self.settingsSaveTimer = timer
    }

    func setSmartMaxMinFan(_ percent: UInt8) {
        autopilot.setMinFanPercent(percent)
        highPowerAutopilot.setMinFanPercent(percent)
        UserDefaults.standard.set(Int(autopilot.minFanPercent), forKey: Config.Key.smartMaxMinFan)
        EventLogger.record("smart max min fan → \(autopilot.minFanPercent)%")
        if anyConnectedCoolerInAuto() { runAutopilot() }
        refresh()
    }

    /// Applies a manual slider position.
    ///
    /// - Parameter alreadySwitching: set when called from `selectMode`, which
    ///   has already taken the lockout — taking it twice would abort the call.
    func applyManualStep(_ index: Int, alreadySwitching: Bool = false) {
        if !alreadySwitching {
            guard beginSwitching() else { return }
        }
        let index = index.clamped(to: CoolingSliderView.indexRange)
        let step = CoolingSliderView.steps[index]
        let targets = resolvedTargetIDs()
        let isBroadcast = (selectedTarget == .all || ble.connectedCount <= 1)

        if isBroadcast {
            setAppMode(.manual)
            UserDefaults.standard.set(index, forKey: Config.Key.manualStep)
            manualTimedOut = false
            if step.mode.isOn { manualTimer.start() } else { manualTimer.stop() }
        }

        for id in targets {
            updateConfig(for: id) {
                $0.appMode = .manual
                $0.manualStep = index
            }
            coolerManualTimedOut.remove(id)
            updateManualTimer(for: id) { timer in
                if step.mode.isOn { timer.start() } else { timer.stop() }
            }

            if !isSafetyGovernorActive {
                applyClampedCooling(to: id,
                                    mode: step.mode,
                                    fanPercent: step.fanPercent,
                                    preferNativeOverclock: false,
                                    force: true)
            } else {
                applyClampedCooling(to: id, mode: .off, fanPercent: 0, preferNativeOverclock: false, force: true)
            }
        }
        if isSafetyGovernorActive {
            EventLogger.record("manual → \(step.name) (held in Standby by Safety Governor < 36°C)")
        } else {
            EventLogger.record("manual → \(step.name) [target=\(isBroadcast ? "all" : "single")]")
        }
        scheduleLedReassertion()
        refresh()
    }

    // ── Manual auto-off ──────────────────────────────────────────────────────

    /// Applies a new limit, asking first when it is "no limit at all".
    ///
    /// The confirmation is the point of the feature: a timer that can be
    /// removed with one unremarkable click on a segmented control is a timer
    /// most people will remove by accident.
    func setManualTimeout(_ timeout: ManualTimer.Timeout) {
        guard timeout == .unlimited else {
            applyManualTimeout(timeout)
            return
        }
        // The menu has already dismissed itself — a modal cannot open under a
        // tracking menu — so the alert goes up on the next turn of the loop.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.confirmUnlimitedManual() {
                self.applyManualTimeout(.unlimited)
            } else {
                // Nothing to undo: the stored timeout never changed, and
                // refresh puts the control back where it was.
                self.refresh()
            }
        }
    }

    private func applyManualTimeout(_ timeout: ManualTimer.Timeout) {
        let targets = resolvedTargetIDs()
        let isBroadcast = (selectedTarget == .all || ble.connectedCount <= 1)
        if isBroadcast {
            manualTimer.setTimeout(timeout, running: appMode == .manual && ble.mode.isOn)
            UserDefaults.standard.set(timeout.rawValue, forKey: Config.Key.manualTimeout)
        }
        for id in targets {
            updateConfig(for: id) { $0.manualTimeout = timeout }
            let running = configForCooler(id: id).appMode == .manual
                && (ble.coolerInfo(id: id)?.mode.isOn == true)
            updateManualTimer(for: id) { $0.setTimeout(timeout, running: running) }
        }
        EventLogger.record("manual auto-off → \(timeout.label)")
        refresh()
    }

    private func confirmUnlimitedManual() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Run Manual cooling with no time limit?"
        alert.informativeText =
            "Manual will then keep the cooler running until you turn it off. "
            + "A thermoelectric plate held below room temperature for hours "
            + "draws moisture out of the air onto itself, and it does that "
            + "whether or not you are at the Mac. The auto-off timer is what "
            + "normally ends a session you forget about."
        alert.addButton(withTitle: "Remove the Limit")
        alert.addButton(withTitle: "Keep the Timer")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Ends a Manual session that has run its course.
    ///
    /// Deliberately stops at "off" rather than handing back to Auto. The whole
    /// premise is that nobody is watching, and Auto would read the temperature
    /// and start the cooler up again within seconds — which is the one outcome
    /// a user who set a one-hour limit did not ask for.
    func expireManualTimerIfDue() {
        var expiredAny = false
        for cooler in ble.connectedCoolers {
            let cfg = configForCooler(id: cooler.id)
            guard cfg.appMode == .manual else { continue }
            let timer = manualTimerForCooler(id: cooler.id)
            guard timer.hasExpired() else { continue }
            updateManualTimer(for: cooler.id) { $0.stop() }
            coolerManualTimedOut.insert(cooler.id)
            updateConfig(for: cooler.id) { $0.manualStep = 0 }
            ble.applyToCooler(id: cooler.id, mode: .off, fanPercent: 0)
            if ble.connectedCount <= 1 {
                manualTimer.stop()
                manualTimedOut = true
                UserDefaults.standard.set(0, forKey: Config.Key.manualStep)
            }
            EventLogger.record("manual auto-off timer expired → \(cooler.profile.modelName) off")
            expiredAny = true
        }
        if expiredAny {
            refresh()
        }
    }

    @objc func turnOff() {
        guard beginSwitching() else { return }
        let targets = resolvedTargetIDs()
        let isBroadcast = (selectedTarget == .all || ble.connectedCount <= 1)
        if isBroadcast {
            setAppMode(.manual)
            manualTimer.stop()
            manualTimedOut = false
            UserDefaults.standard.set(0, forKey: Config.Key.manualStep)
        }
        for id in targets {
            updateConfig(for: id) {
                $0.appMode = .manual
                $0.manualStep = 0
            }
            updateManualTimer(for: id) { $0.stop() }
            coolerManualTimedOut.remove(id)
            ble.applyToCooler(id: id, mode: .off, fanPercent: 0)
        }
        EventLogger.record("manual → off [target=\(isBroadcast ? "all" : "single")]")
        scheduleLedReassertion()
        refresh()
    }

    @objc func turnOffAndQuit() {
        setAppMode(.manual)
        UserDefaults.standard.set(0, forKey: Config.Key.manualStep)
        for cooler in ble.connectedCoolers {
            updateConfig(for: cooler.id) {
                $0.appMode = .manual
                $0.manualStep = 0
            }
        }
        EventLogger.record("turn off & quit (user)")
        NSApp.terminate(self)
    }

    /// Sets and persists the active control loop.
    private func setAppMode(_ mode: AppMode) {
        appMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Config.Key.appMode)
    }

    private func setTurboPreset(_ preset: TurboPreset) {
        turboPreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: Config.Key.turboPreset)
    }

    func setLowTec(_ enabled: Bool) {
        guard !isSwitching else { return }
        let targetId: UUID?
        if case .single(let id) = selectedTarget {
            targetId = id
        } else {
            targetId = nil
        }
        ble.setLowTec(enabled: enabled, forCoolerId: targetId)
        EventLogger.record("Low-TEC → \(enabled ? "ON" : "OFF") [target=\(targetId == nil ? "all" : "single")]")
        refresh()
    }

    func setMultiCooler(_ enabled: Bool) {
        ble.setMultiCoolerEnabled(enabled)
        if !enabled {
            selectedTarget = .all
            if isAddingDevice {
                isAddingDevice = false
                ble.cancelDiscoveryScan()
            }
        }
        refresh()
    }

    func setShowMenuBarBattery(_ enabled: Bool) {
        showMenuBarBattery = enabled
        UserDefaults.standard.set(enabled, forKey: Config.Key.showMenuBarBattery)
        lastMenuBarTitleKey = nil
        EventLogger.record("menu-bar battery → \(enabled ? "ON" : "OFF")")
        refresh()
    }

    func addCooler() {
        guard ble.isMultiCoolerEnabled else { return }
        isAddingDevice = true
        ble.scanToAddDevice()
        EventLogger.record("multi-cooler — add cooler scan requested")
        refresh()
    }

    func cancelAddCooler() {
        isAddingDevice = false
        ble.cancelDiscoveryScan()
        refresh()
    }

    func removeCooler(id: UUID) {
        if selectedTarget == .single(id) {
            selectedTarget = .all
        }
        coolerManualTimers.removeValue(forKey: id)
        coolerManualTimedOut.remove(id)
        hotSideProtectors.removeValue(forKey: id)
        lastWrittenAutoLedColor.removeValue(forKey: id)
        lastWrittenAutoLedTime.removeValue(forKey: id)
        ble.disconnectCooler(id: id)
        EventLogger.record("multi-cooler — removed cooler \(id.uuidString.prefix(8))")
        refresh()
    }

    // ── LED ──────────────────────────────────────────────────────────────────

    func applyLedEffect(_ effect: LedEffect) {
        guard !isSwitching else { return }
        let targets = resolvedTargetIDs()
        let isBroadcast = (selectedTarget == .all || ble.connectedCount <= 1)
        if isBroadcast {
            UserDefaults.standard.set(effect.rawValue, forKey: Config.Key.ledEffect)
            led.syncStateFromGlobal(effect: effect)
        }
        for id in targets {
            updateConfig(for: id) { $0.ledEffect = effect }
            lastWrittenAutoLedColor[id] = nil
            lastWrittenAutoLedTime[id] = nil
            pushLedForCooler(id: id, force: true)
        }
        EventLogger.record("LED effect → \(effect.title) [target=\(isBroadcast ? "all" : "single")]")
        refresh()
    }

    func applyBreathStyle(_ style: BreathStyle) {
        guard !isSwitching else { return }
        let targets = resolvedTargetIDs()
        let isBroadcast = (selectedTarget == .all || ble.connectedCount <= 1)
        if isBroadcast {
            UserDefaults.standard.set(style.rawValue, forKey: Config.Key.breathStyle)
            led.syncStateFromGlobal(breathStyle: style)
        }
        for id in targets {
            updateConfig(for: id) { $0.breathStyle = style }
            if configForCooler(id: id).ledEffect == .breath {
                pushLedForCooler(id: id, force: true)
            }
        }
        EventLogger.record("LED breath style → \(style.title) [target=\(isBroadcast ? "all" : "single")]")
        refresh()
    }

    /// Fires as the hue bar is dragged (`isFinal == false`) and once on release (`isFinal == true`).
    /// Flash-backed coolers (REDMAGIC 5 Pro) defer BLE writes until `isFinal == true` to match
    /// official Touwan (`ColorSeekBar.onStopTrackingTouch`), while RAM-backed coolers update live.
    func applyLedHue(_ hue: Double, isFinal: Bool = true) {
        let clamped = hue.clamped(to: 0...1)
        let targets = resolvedTargetIDs()
        let isBroadcast = (selectedTarget == .all || ble.connectedCount <= 1)
        if isBroadcast {
            UserDefaults.standard.set(clamped, forKey: Config.Key.ledHue)
            led.syncStateFromGlobal(hue: clamped)
        }
        for id in targets {
            updateConfig(for: id) { $0.ledHue = clamped }
            if configForCooler(id: id).usesPickedColor {
                if !isFinal,
                   let info = ble.coolerInfo(id: id),
                   RedMagicDriver.shouldDeferHueWriteUntilMouseUp(profile: info.profile) {
                    continue
                }
                pushLedForCooler(id: id, force: true)
            }
        }
        refresh()
    }

    // ── Connection ───────────────────────────────────────────────────────────

    @objc func connectDevice() {
        guard ble.phase.allowsConnectAction else { return }

        if ble.phase == .reconnecting {
            // Already auto-reconnecting on a backoff timer — retry immediately
            // without wiping the user's active Auto/Turbo/Manual mode.
            ble.startScanning(userInitiated: true)
            EventLogger.record("reconnect requested (immediate retry)")
        } else {
            // Reconnect to the saved cooler and, once linked, command it off as a
            // known starting state — see `turnOffOnConnect`. Deliberately *not*
            // resetForRescan(), which forgets the device; that's "Change Device".
            prepareForExplicitConnection()
            ble.startScanning(userInitiated: true)
            EventLogger.record("connect requested")
        }
        refresh()
    }

    @objc func changeDevice() {
        isAddingDevice = false
        scanAgainForDevices()
    }

    /// Enters the inline picker state and starts discovery over. In additive
    /// Multi-Cooler mode, scans for another cooler without dropping live links.
    func scanAgainForDevices() {
        if isAddingDevice && ble.isMultiCoolerEnabled && ble.isConnected {
            ble.scanToAddDevice()
            EventLogger.record("multi-cooler — rescan requested")
            refresh()
            return
        }
        isAddingDevice = false
        isSelectingDevice = true
        ble.resetForRescan()
        ble.startScanning(userInitiated: true, forceDiscovery: true)
        EventLogger.record("device scan requested")
        refresh()
    }

    /// Connects only after an explicit click on a discovered device row.
    func selectDiscoveredDevice(_ device: CoolerBLEManager.DiscoveredDevice) {
        guard let profile = device.profile else { return }
        if isAddingDevice && ble.isMultiCoolerEnabled && ble.isConnected {
            isAddingDevice = false
            ble.connect(to: device, additive: true)
            EventLogger.record("multi-cooler — added device: \(profile.modelName)")
            refresh()
            return
        }
        isAddingDevice = false
        isSelectingDevice = false
        prepareForExplicitConnection()
        ble.connect(to: device, additive: false)
        EventLogger.record("device selected: \(profile.modelName)")
        refresh()
    }

    /// A fresh user-requested connection always starts in Auto. The switch is
    /// hidden until the link is ready, so Auto is the first state they see.
    private func prepareForExplicitConnection() {
        turnOffOnConnect = true
        setAppMode(.auto)
    }

    /// Brings the Bluetooth adapter up for the first time, which is what makes
    /// macOS ask. Nothing else in the app touches Bluetooth before this, so the
    /// prompt only ever appears in answer to a press of "Allow Bluetooth
    /// Access" — never on top of a menu the user has only just opened.
    func requestBluetoothAccess() {
        ble.requestPermission()
        EventLogger.record("bluetooth permission requested")
        refresh()
    }

    /// The recovery path once access has been refused: nothing the app does can
    /// re-ask, so hand the user straight to the pane that can.
    func openBluetoothSettings() {
        NSWorkspace.shared.open(Config.Links.bluetoothPrivacySettings)
        EventLogger.record("bluetooth settings opened")
    }

    /// Opens the porting guide, for someone whose cooler the app can see but
    /// has no profile for.
    func openAddingDevicesGuide() {
        NSWorkspace.shared.open(Config.Links.addingDevices)
        EventLogger.record("adding-devices guide opened")
    }

    // ── Updates ──────────────────────────────────────────────────────────────

    /// Installs the offered release — on a click, and only on a click.
    ///
    /// This used to run the moment a release was noticed, which meant the app
    /// replaced itself and relaunched while someone was using it. Noticing a
    /// release now only raises the banner; pressing it lands here.
    ///
    /// The cooler is commanded off first. The install swaps the running app and
    /// restarts it, and for the seconds in between there is nothing driving the
    /// hardware — the same reason quitting turns it off.
    func installUpdateNow() {
        guard let update = updates.available else { return }
        // Nothing left to install (or release ships without a DMG, e.g. ZIP);
        // open the release page directly without shutting off the cooler.
        if installer.state == .failed || update.dmgURL == nil {
            openReleasePage()
            return
        }
        guard installer.state == .idle else { return }

        if ble.isConnected {
            setAppMode(.manual)
            UserDefaults.standard.set(0, forKey: Config.Key.manualStep)
            ble.apply(mode: .off, fanPercent: 0)
        }
        EventLogger.record("update install requested: \(update.tag)")
        installer.install(update)
        refresh()
    }

    /// Opens the release page in the browser — the update banner's click, and
    /// the fallback when an install fails or a release ships without a DMG.
    func openReleasePage() {
        guard let update = updates.available else { return }
        NSWorkspace.shared.open(update.page)
        EventLogger.record("update page opened: \(update.tag)")
    }

    @objc func skipThisVersion() {
        updates.skipAvailable()
        refresh()
    }

}
