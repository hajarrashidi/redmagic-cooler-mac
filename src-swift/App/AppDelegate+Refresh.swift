import AppKit

/// Pushes current state into the UI.
///
/// One function drives every visual element, called after anything changes and
/// once a second from the tick. That's deliberate: with a menu this stateful,
/// scattered incremental updates are how rows end up contradicting each other.
/// Recomputing everything is cheap and always self-consistent.
extension AppDelegate {

    func refresh() {
        let connected = ble.isConnected
        // If the individually selected cooler disconnected or dropped back to 1 cooler,
        // revert target cleanly to `.all`.
        if case .single(let id) = selectedTarget,
           ble.connectedCount < 2 || ble.coolerInfo(id: id)?.isConnected != true {
            selectedTarget = .all
        }

        let cfg = displayedControlConfig()
        let focusedCooler: CoolerBLEManager.ConnectedCoolerInfo? = {
            if case .single(let id) = selectedTarget { return ble.coolerInfo(id: id) }
            return nil
        }()
        let targetCoolerOn: Bool = {
            guard connected else { return false }
            if let focusedCooler { return focusedCooler.mode.isOn }
            return ble.anyCoolerOn
        }()
        let isManual = (cfg.appMode == .manual)
        let pickingDevice = !connected && !ble.phase.isBusy
                         && (isSelectingDevice || !ble.hasKnownDevice)
        let addingDevice = connected && ble.isMultiCoolerEnabled && isAddingDevice

        refreshUpdateNotice()
        refreshControls(cfg: cfg, focusedCooler: focusedCooler, isManual: isManual, addingDevice: addingDevice)
        refreshVisibility(connected: connected, targetCoolerOn: targetCoolerOn, cfg: cfg,
                          focusedCooler: focusedCooler, pickingDevice: pickingDevice, addingDevice: addingDevice)
        refreshSettingsItems(connected: connected, targetCoolerOn: targetCoolerOn,
                             pickingDevice: pickingDevice, addingDevice: addingDevice)
        refreshStatusItemButton()
        refreshCards(connected: connected)
    }

    // ── Update notice ────────────────────────────────────────────────────────

    /// Shows the update row only while a newer, unskipped release is known,
    /// narrating the automatic install as it runs. Independent of the
    /// connection state — an update matters whether or not a cooler is
    /// attached. Clicking the banner always opens the release page; while an
    /// install is in flight that is the only thing left to offer (the notes),
    /// and afterwards it is the fallback.
    private func refreshUpdateNotice() {
        let update = updates.available
        let installing = installer.state == .downloading || installer.state == .installing
        rows.updateBanner.isHidden = (update == nil)
        // Skipping mid-install could not stop the swap already running; the
        // row bows out once the download starts.
        rows.skipUpdate.isHidden = (update == nil) || installing

        // Whichever row is first owns the window's top corners — see
        // `UIStyle.menuBackdrop`. The banner takes that job on the rare
        // occasions it appears, and hands it back to the card afterwards.
        let bannerLeads = (update != nil)
        updateBanner.menuEdges = bannerLeads ? .top : []
        statusCard.menuEdges = bannerLeads ? [] : .top

        guard let update else { return }
        switch installer.state {
        case .idle:
            if update.dmgURL != nil {
                updateBanner.configure(style: .info,
                                       text: "Version \(update.displayVersion) — install now",
                                       symbol: "arrow.down.circle.fill",
                                       showSpinner: false)
            } else {
                updateBanner.configure(style: .info,
                                       text: "Version \(update.displayVersion) available — view release",
                                       symbol: "arrow.up.right.circle.fill",
                                       showSpinner: false)
            }
        case .downloading:
            updateBanner.configure(style: .info,
                                   text: "Downloading version \(update.displayVersion)…",
                                   symbol: "arrow.down.circle.fill",
                                   showSpinner: true)
        case .installing:
            updateBanner.configure(style: .info,
                                   text: "Installing version \(update.displayVersion)…",
                                   symbol: "arrow.down.circle.fill",
                                   showSpinner: true)
        case .failed:
            updateBanner.configure(style: .warning,
                                   text: "Update failed — open the release page",
                                   symbol: "exclamationmark.triangle.fill",
                                   showSpinner: false)
        }
    }

    // ── Control values ───────────────────────────────────────────────────────

    private func refreshControls(cfg: CoolerControlConfig,
                                 focusedCooler: CoolerBLEManager.ConnectedCoolerInfo?,
                                 isManual: Bool,
                                 addingDevice: Bool) {
        let enabled = !isSwitching && !isInstallingUpdate

        targetBar.configure(coolers: ble.connectedCoolers, selected: selectedTarget)
        targetBar.setEnabled(enabled)

        modeSwitch.setMode(cfg.appMode)
        modeSwitch.setEnabled(enabled)

        turboPresetPicker.setPreset(cfg.turboPreset)
        turboPresetPicker.setEnabled(enabled)

        let activeProfile = focusedCooler?.profile ?? ble.profile
        let activeCurve = StepLadderCurve.forProfile(activeProfile)
        let activeAutopilot = autopilotPolicy(for: activeCurve)
        autoOptions.configure(currentTier: activeAutopilot.currentTier,
                              dieTempC: thermal.dieTemperatureC,
                              isSafetyActive: isSafetyGovernorActive,
                              curve: activeCurve)
        autoOptions.setEnabled(enabled)

        if !isSwitching {
            if isManual {
                let liveMode = focusedCooler?.mode ?? ble.mode
                let liveFan = focusedCooler?.fanPercent ?? ble.fanPercent
                let hotCapped = activeHotSideWarning(focusedCooler: focusedCooler) != nil
                let stepIdx = (focusedCooler != nil || hotCapped)
                    ? cfg.manualStep
                    : CoolingSliderView.step(matching: liveMode, fanPercent: liveFan)
                coolingSlider.setStep(stepIdx)
            } else {
                coolingSlider.setStep(0)
            }
        }
        coolingSlider.setEnabled(enabled)

        let activeTimer: ManualTimer = focusedCooler.map { manualTimerForCooler(id: $0.id) } ?? manualTimer
        manualTimerRow.setTimeout(cfg.manualTimeout)
        manualTimerRow.setRemaining(activeTimer.remainingText())
        manualTimerRow.setEnabled(enabled)

        lowTecToggle.setState(focusedCooler != nil ? focusedCooler?.lowTecEnabled : ble.lowTecEnabled)
        lowTecToggle.setEnabled(enabled)

        multiCoolerToggle.setOn(ble.isMultiCoolerEnabled)
        multiCoolerToggle.setEnabled(!isInstallingUpdate)

        menuBarBatteryToggle.setOn(showMenuBarBattery)
        menuBarBatteryToggle.setEnabled(!isInstallingUpdate)

        devicePicker.setState(phase: ble.phase,
                              isScanning: ble.isScanning,
                              permission: ble.permission,
                              actionsEnabled: !isInstallingUpdate,
                              connectedIDs: ble.activePeripheralIDs,
                              isAddingMode: addingDevice)

        effectPicker.setSelected(cfg.ledEffect)
        effectPicker.setEnabled(enabled)
        let ledTargets: [CoolerBLEManager.ConnectedCoolerInfo] = focusedCooler.map { [$0] } ?? ble.connectedCoolers
        effectPicker.setCoolerAutoAvailable(ledTargets.contains { $0.profile.brand == "REDMAGIC" })
        breathToggle.setStyle(cfg.breathStyle)
        breathToggle.setEnabled(enabled)
        colorPicker.setHue(cfg.ledHue)
    }

    // ── Row visibility ───────────────────────────────────────────────────────

    private func refreshVisibility(connected: Bool,
                                   targetCoolerOn: Bool,
                                   cfg: CoolerControlConfig,
                                   focusedCooler: CoolerBLEManager.ConnectedCoolerInfo?,
                                   pickingDevice: Bool,
                                   addingDevice: Bool) {
        let showPicker = pickingDevice || addingDevice
        let showTargetBar = connected && ble.connectedCount >= 2
        let targetSupportsLowTec = focusedCooler?.supportsLowTec ?? ble.supportsLowTec
        let targetSupportsNativeOverclock = focusedCooler?.supportsNativeOverclock ?? ble.supportsNativeOverclock

        rows.devicePicker.isHidden = !showPicker
        rows.devicesHeader.isHidden = !showPicker
        rows.coolerPanel.isHidden = pickingDevice
        rows.targetBar.isHidden = !showTargetBar

        rows.coolingHeader.isHidden = !connected
        rows.modeSwitch.isHidden = !connected
        rows.autoOptions.isHidden = !connected || (cfg.appMode != .auto)
        rows.turboPreset.isHidden = !connected || (cfg.appMode != .turbo) || !targetSupportsNativeOverclock
        rows.turboStatus.isHidden = !connected || (cfg.appMode != .turbo)
        rows.coolingSlider.isHidden = !connected || (cfg.appMode != .manual)
        rows.manualTimer.isHidden = !connected || (cfg.appMode != .manual)
        rows.lowTecToggle.isHidden = !connected || !targetSupportsLowTec
        rows.ledHeader.isHidden = !connected
        rows.effect.isHidden = !connected
        rows.breathToggle.isHidden = !connected || cfg.ledEffect != .breath
        rows.color.isHidden = !connected || !cfg.usesPickedColor

        applyPanelSegments(to: [
            (modeSwitch, !rows.modeSwitch.isHidden),
            (autoOptions, !rows.autoOptions.isHidden),
            (turboPresetPicker, !rows.turboPreset.isHidden),
            (turboStatus, !rows.turboStatus.isHidden),
            (coolingSlider, !rows.coolingSlider.isHidden),
            (manualTimerRow, !rows.manualTimer.isHidden),
            (lowTecToggle, !rows.lowTecToggle.isHidden),
        ])
        applyPanelSegments(to: [
            (effectPicker, !rows.effect.isHidden),
            (breathToggle, !rows.breathToggle.isHidden),
            (colorPicker, !rows.color.isHidden),
        ])

        rows.turnOff.isHidden = !targetCoolerOn
        rows.menuBarBatteryToggle.isHidden = (battery == nil)
        rows.addCooler.isHidden = !(ble.isMultiCoolerEnabled && connected && !showPicker)
        rows.changeDevice.isHidden = showPicker
    }

    /// Hands each visible row its slice of the section panel — first rounds the
    /// top, last rounds the bottom, a sole survivor rounds both.
    private func applyPanelSegments(to rows: [(view: PanelRowView, visible: Bool)]) {
        let visible = rows.filter(\.visible).map(\.view)
        for (index, view) in visible.enumerated() {
            let top = (index == 0)
            let bottom = (index == visible.count - 1)
            view.panelSegment = top && bottom ? .only
                              : top ? .top
                              : bottom ? .bottom : .middle
        }
    }

    private func refreshSettingsItems(connected: Bool, targetCoolerOn: Bool,
                                      pickingDevice: Bool, addingDevice: Bool) {
        let showPicker = pickingDevice || addingDevice
        let showAdd = ble.isMultiCoolerEnabled && connected && !showPicker
        for row in [turnOffRow, addCoolerRow, changeDeviceRow, turnOffQuitRow] {
            row?.isEnabled = !isInstallingUpdate
        }

        // Mirrors the isHidden decisions made for these rows elsewhere in this
        // file, so the panel's corners always land on the rows actually shown.
        applyPanelSegments(to: [
            (turnOffRow, targetCoolerOn),
            (multiCoolerToggle, true),
            (menuBarBatteryToggle, battery != nil),
            (addCoolerRow, showAdd),
            (changeDeviceRow, !showPicker),
            (turnOffQuitRow, true),
        ])
    }

    // ── Menu-bar button ──────────────────────────────────────────────────────

    func refreshStatusItemButton() {
        guard let button = statusItem.button else { return }
        let temperature = SystemInfo.formatTemp(thermal.dieTemperatureC, degreeOnly: true)
        let appearanceMatch = button.effectiveAppearance.bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
        let isDarkMenuBar = (appearanceMatch == .darkAqua || appearanceMatch == .vibrantDark)
        let activeBattery = showMenuBarBattery ? battery : nil
        let hasText = !temperature.isEmpty || activeBattery != nil

        button.imagePosition = hasText ? .imageLeading : .imageOnly

        let titleKey: String
        if let activeBattery {
            titleKey = "\(temperature)|\(activeBattery.percentage)|\(activeBattery.isCharging)|\(activeBattery.isPluggedIn)|\(isDarkMenuBar)"
        } else {
            titleKey = "\(temperature)|off|\(isDarkMenuBar)"
        }

        if titleKey != lastMenuBarTitleKey {
            lastMenuBarTitleKey = titleKey
            let menuFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
            let textAttrs: [NSAttributedString.Key: Any] = [.font: menuFont]

            if let activeBattery {
                let cacheKey = MenuBarBatteryGlyph.CacheKey(
                    percentage: activeBattery.percentage,
                    isCharging: activeBattery.isCharging,
                    isPluggedIn: activeBattery.isPluggedIn,
                    isDarkMenuBar: isDarkMenuBar
                )
                if cacheKey != menuBarBatteryCacheKey || menuBarBatteryImage == nil {
                    menuBarBatteryCacheKey = cacheKey
                    menuBarBatteryImage = MenuBarBatteryGlyph.image(for: activeBattery, isDarkMenuBar: isDarkMenuBar)
                }

                let attr = NSMutableAttributedString()
                if !temperature.isEmpty {
                    attr.append(NSAttributedString(string: " \(temperature)  ", attributes: textAttrs))
                } else {
                    attr.append(NSAttributedString(string: " ", attributes: textAttrs))
                }
                if let batteryImg = menuBarBatteryImage {
                    let attachment = NSTextAttachment()
                    attachment.image = batteryImg
                    let yOffset = ((menuFont.capHeight - MenuBarBatteryGlyph.size.height) / 2.0 * 2.0).rounded() / 2.0
                    attachment.bounds = NSRect(origin: NSPoint(x: 0, y: yOffset), size: MenuBarBatteryGlyph.size)
                    attr.append(NSAttributedString(attachment: attachment))
                }
                attr.append(NSAttributedString(
                    string: " \(BatteryMonitor.formatMenuBarPercentage(activeBattery))",
                    attributes: textAttrs
                ))
                button.attributedTitle = attr
            } else {
                button.attributedTitle = NSAttributedString(
                    string: temperature.isEmpty ? "" : " \(temperature)",
                    attributes: textAttrs
                )
            }
        }

        // Drawn in its final colour rather than tinted: macOS manages the
        // tint of *template* images in the menu bar itself and ignores
        // contentTintColor there, so a template mark can't be forced white.
        // Adapts to dark vs light menu bar appearance so the mark stays crisp on both.
        let markColor: NSColor = isDarkMenuBar ? .white : .black

        if markColor != menuBarIconColor {
            menuBarIconColor = markColor
            button.image = RedMagicLogo.image(size: 16, color: markColor)
        }
        button.contentTintColor = nil

        let status: String
        if ble.connectedCount >= 2 {
            status = "\(ble.connectedCount) Coolers Conectados (\(ble.fanPercent)% fan)"
        } else if ble.isConnected {
            status = "\(ble.profile?.modelName ?? "Cooler"): Conectado (\(ble.fanPercent)% fan)"
        } else {
            status = "Cooler: Desconectado"
        }
        var toolTipParts = ["Smart Cooler Control", status, "SoC: \(SystemInfo.formatTemp(thermal.dieTemperatureC))"]
        if let battery {
            toolTipParts.append("Bateria: \(BatteryMonitor.formatStatusDetail(battery))")
        }
        if ble.isConnected, let coolerStats = CoolerPanelView.formatTelemetry(telemetry) {
            toolTipParts.append("Cooler: \(coolerStats)")
        }
        if let freq = frequencyMonitor?.current {
            if freq.cpuMHz > 0 {
                let maxInfo = freq.maxCpuMHz > 0 ? " (Máx \(FrequencyMonitor.formatFreq(freq.maxCpuMHz)))" : ""
                toolTipParts.append("CPU: \(freq.cpuFormatted)\(maxInfo)")
            }
            if freq.gpuMHz > 0 {
                let maxInfo = freq.maxGpuMHz > 0 ? " (Máx \(FrequencyMonitor.formatFreq(freq.maxGpuMHz)))" : ""
                toolTipParts.append("GPU: \(freq.gpuFormatted)\(maxInfo)")
            }
            if let ane = freq.ane, ane.isSupported {
                toolTipParts.append("ANE: \(FrequencyMonitor.formatANEStatus(ane))")
            }
        }
        button.toolTip = toolTipParts.joined(separator: "\n")
    }

    // ── Status card and cooler panel ─────────────────────────────────────────

    func refreshCards(connected: Bool) {
        let pickingDevice = !connected && !ble.phase.isBusy
                         && (isSelectingDevice || !ble.hasKnownDevice)
        statusCard.panelSegment = pickingDevice ? .only : .top
        coolerPanel.panelSegment = .bottom

        let freq = frequencyMonitor?.current
        statusCard.update(StatusCardView.ViewModel(
            dieTempC: thermal.dieTemperatureC,
            thermalState: thermal.thermalState,
            cpuTempC: thermal.cpuTempC,
            gpuTempC: thermal.gpuTempC,
            socTempC: thermal.socTempC,
            batteryTempC: thermal.batteryTempC,
            battery: battery,
            storageTempC: thermal.storageTempC,
            history: thermalHistory.snapshot(),
            cpuMHz: (freq?.cpuMHz ?? 0) > 0 ? freq?.cpuMHz : nil,
            gpuMHz: (freq?.gpuMHz ?? 0) > 0 ? freq?.gpuMHz : nil,
            maxCpuMHz: (freq?.maxCpuMHz ?? 0) > 0 ? freq?.maxCpuMHz : nil,
            maxGpuMHz: (freq?.maxGpuMHz ?? 0) > 0 ? freq?.maxGpuMHz : nil,
            ane: freq?.ane))

        let cfg = displayedControlConfig()
        let focusedCooler: CoolerBLEManager.ConnectedCoolerInfo? = {
            if case .single(let id) = selectedTarget { return ble.coolerInfo(id: id) }
            return nil
        }()
        let targetSupportsNativeOverclock = focusedCooler?.supportsNativeOverclock ?? ble.supportsNativeOverclock
        let activeNativeOverclock = (cfg.appMode == .turbo)
            && targetSupportsNativeOverclock
            && (cfg.turboPreset == .nativeOverclock)

        let activeProfile = focusedCooler?.profile ?? ble.profile
        let activeAutopilot = autopilotPolicy(for: activeProfile)
        let statusDetail: String?
        if connected {
            if isSafetyGovernorActive {
                statusDetail = "🛡️ Safety Intercepted (< 36°C)"
            } else if cfg.appMode == .turbo {
                statusDetail = activeNativeOverclock ? "Overclock Nativo BR64" : "Turbo Max Boost (100%)"
            } else if cfg.appMode == .manual {
                let liveOn = focusedCooler?.mode.isOn ?? ble.mode.isOn
                let liveFan = focusedCooler?.fanPercent ?? ble.fanPercent
                statusDetail = liveOn ? "Manual Cooling (\(liveFan)%)" : "Standby"
            } else {
                if activeAutopilot.currentTier == .standby {
                    statusDetail = "Auto Standby (Idle < \(Int(round(activeAutopilot.wakeThresholdC)))°C)"
                } else {
                    statusDetail = "Auto \(activeAutopilot.currentTier.label)"
                }
            }
        } else {
            statusDetail = nil
        }

        let liveTelemetry = focusedCooler?.telemetry ?? ble.primaryTelemetry ?? telemetry
        let ratedW = focusedCooler?.profile.ratedWatts ?? ble.profile?.ratedWatts
        turboStatus.configure(ratedWatts: ratedW,
                              telemetry: liveTelemetry,
                              nativeOverclock: activeNativeOverclock)

        let coolerModes: [UUID: AppMode] = Dictionary(uniqueKeysWithValues: ble.connectedCoolers.map {
            ($0.id, configForCooler(id: $0.id).appMode)
        })
        let coolerTurboPresets: [UUID: TurboPreset] = Dictionary(uniqueKeysWithValues: ble.connectedCoolers.map {
            ($0.id, configForCooler(id: $0.id).turboPreset)
        })

        coolerPanel.update(CoolerPanelView.ViewModel(
            isConnected: connected,
            phase: ble.phase,
            deviceModelName: ble.profile?.modelName,
            connectedCoolers: ble.connectedCoolers,
            coolerAppModes: coolerModes,
            coolerTurboPresets: coolerTurboPresets,
            selectedTarget: selectedTarget,
            telemetry: liveTelemetry,
            mode: ble.mode,
            fanPercent: ble.fanPercent,
            statusDetail: statusDetail,
            deviceLooksPoweredOff: switchMonitor.looksPoweredOff,
            note: coolerNote(connected: connected,
                             cfg: cfg,
                             focusedCooler: focusedCooler,
                             activeNativeOverclock: activeNativeOverclock),
            actionsEnabled: !isInstallingUpdate))
    }

    /// The single thing the cooler panel says beyond its numbers, chosen in
    /// priority order.
    ///
    /// These were four banner rows that decided independently whether to
    /// appear, and the decisions had to be kept from contradicting each
    /// other — the manual reminder suppressed while switching, and again while
    /// the device's own switch was off, because two stacked warnings bury the
    /// one that explains what the user is actually seeing. As a single choice
    /// that can't happen: the most urgent fact wins, and the rest wait.
    private func activeHotSideWarning(
        focusedCooler: CoolerBLEManager.ConnectedCoolerInfo?
    ) -> (hotC: Int, capLabel: String)? {
        let candidates: [CoolerBLEManager.ConnectedCoolerInfo]
        if let focusedCooler {
            candidates = [focusedCooler]
        } else {
            candidates = ble.connectedCoolers
        }
        var hottest: (hotC: Int, capLabel: String)?
        for cooler in candidates {
            guard let protector = hotSideProtectors[cooler.id], protector.isThrottled else { continue }
            let desired = desiredUnconstrainedCommand(for: cooler.id)
            guard protector.isEffectivelyCapping(mode: desired.mode,
                                                 fanPercent: desired.fanPercent,
                                                 preferNativeOverclock: desired.preferNativeOverclock) else { continue }
            let hotC = cooler.telemetry?.hotC ?? protector.latestHotC ?? Config.Safety.hotSideThrottleTriggerC
            let label = protector.cap.displayLabel(for: cooler.profile)
            if hottest == nil || hotC > hottest!.hotC {
                hottest = (hotC: hotC, capLabel: label)
            }
        }
        return hottest
    }

    private func coolerNote(connected: Bool,
                            cfg: CoolerControlConfig,
                            focusedCooler: CoolerBLEManager.ConnectedCoolerInfo?,
                            activeNativeOverclock: Bool) -> CoolerPanelView.Note? {
        guard connected else { return nil }
        if isSwitching { return .switching }
        if isSafetyGovernorActive {
            return .safetyIntercepted(cutoffC: Config.Safety.condensationCutoffC,
                                      rearmC: Config.Safety.condensationRearmC)
        }
        if switchMonitor.looksPoweredOff { return .powerSwitchOff }
        if let hotWarning = activeHotSideWarning(focusedCooler: focusedCooler) {
            return .hotSideThrottled(hotC: hotWarning.hotC, capLabel: hotWarning.capLabel)
        }
        if ble.anyInsufficientPower {
            return .insufficientPower
        }
        if cfg.appMode == .turbo {
            return activeNativeOverclock ? .turboNativeOverclock : .turboMax
        }
        if cfg.appMode == .manual {
            guard ble.mode.isOn else {
                // Off, and the user didn't do it — say who did.
                return manualTimedOut ? .manualTimedOut : nil
            }
            // "Stays on" is the honest line only when nothing else will end the
            // session. With a limit running, the countdown beside the picker
            // already says when it ends, and this would contradict it.
            return manualTimer.deadline == nil ? .manualStaysOn : nil
        }
        // Auto below its threshold: doing nothing, on purpose.
        return ble.mode.isOn ? nil : .autoWaiting(shutoffC: Int(round(autopilot.wakeThresholdC)))
    }

}
