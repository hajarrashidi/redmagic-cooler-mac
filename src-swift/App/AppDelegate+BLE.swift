import AppKit

/// Device callbacks from the active cooler connection.
extension AppDelegate: CoolerBLEManagerDelegate {

    func bleManager(_ manager: CoolerBLEManager,
                    needsDeviceSelection devices: [CoolerBLEManager.DiscoveredDevice]) {
        isSelectingDevice = true
        devicePicker.updateDevices(devices)
        refresh()
    }

    func bleManager(_ manager: CoolerBLEManager, didChangePhase phase: ConnectionPhase) {
        refresh()
    }

    func bleManager(_ manager: CoolerBLEManager, didChangeConnected isConnected: Bool) {
        if isConnected {
            // Seed the telemetry clock at connect, so a device that never sends
            // a frame still registers as silent rather than as "no data yet".
            lastTelemetryAt = Date().timeIntervalSince1970
        } else {
            // Stale telemetry is worse than none — it would keep showing the
            // last reading as though the cooler were still reporting.
            telemetry = nil
            mountAttached = nil
            lastTelemetryAt = nil
            isAddingDevice = false
            hotSideProtectors.removeAll()
            switchMonitor.reset()
        }
        refresh()
        writeProbeSnapshot()
    }

    func bleManager(_ manager: CoolerBLEManager, didConnectCooler cooler: CoolerBLEManager.ConnectedCoolerInfo) {
        onCoolerConnected(cooler)
        refresh()
        writeProbeSnapshot()
    }

    /// Re-evaluates whether the cooler's physical switch looks off. Driven from
    /// the tick rather than from telemetry, because *silence* is one of the
    /// tells and silence produces no callback to hang this off.
    func updateSwitchMonitor() {
        guard ble.connectedCount == 1,
              let profile = ble.profile, profile.hasPhysicalPowerSwitch,
              ble.isConnected, let lastTelemetryAt else {
            switchMonitor.reset()
            return
        }
        let now = Date().timeIntervalSince1970
        switchMonitor.update(isCommandedOn: ble.mode.isOn,
                             fanRPM: telemetry?.fanRPM,
                             secondsSinceLastFrame: now - lastTelemetryAt,
                             now: now)
    }

    private func onCoolerConnected(_ cooler: CoolerBLEManager.ConnectedCoolerInfo) {
        guard !isPoweringDown else {
            EventLogger.record("connected (\(cooler.profile.modelName)) during sleep/power-down — deferring sync until wake")
            return
        }
        sampleThermal()
        let isAdditional = ble.connectedCount > 1

        if !isAdditional {
            if turnOffOnConnect {
                turnOffOnConnect = false
                resetAllAutopilotsStandby(isStandby: true)
            }
            if cooler.supportsLowTec {
                EventLogger.record("connected (\(cooler.profile.modelName)) — deferring \(appMode.rawValue) sync 1.00s for BR64 initial state readback")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.00) { [weak self] in
                    guard let self, !self.isPoweringDown, self.ble.isConnected else { return }
                    EventLogger.record("connected — syncing \(self.appMode.rawValue) mode to hardware")
                    self.syncHardwareToActiveMode(force: true)
                }
            } else {
                EventLogger.record("connected (\(cooler.profile.modelName)) — syncing \(appMode.rawValue) mode to hardware")
                syncHardwareToActiveMode(force: true)
            }
        } else {
            // Secondary cooler joining in Multi-Cooler mode: apply its own saved config
            // (or seeded default) without disrupting already-running coolers.
            let syncJoined: () -> Void = { [weak self] in
                guard let self, !self.isPoweringDown, self.ble.coolerInfo(id: cooler.id)?.isConnected == true else { return }
                let cfg = self.configForCooler(id: cooler.id)
                if cfg.appMode == .auto {
                    let joinedCurve = StepLadderCurve.forProfile(cooler.profile)
                    let otherOnSameCurve = self.ble.connectedCoolers.contains {
                        $0.id != cooler.id
                            && self.configForCooler(id: $0.id).appMode == .auto
                            && StepLadderCurve.forProfile($0.profile) == joinedCurve
                    }
                    if !otherOnSameCurve {
                        self.autopilotPolicy(for: joinedCurve).resetStandby(isStandby: true)
                    }
                }
                EventLogger.record("multi-cooler — syncing joined \(cooler.profile.modelName) to \(cfg.appMode.rawValue)")
                self.applyHardwareForCooler(id: cooler.id, force: true)
            }
            if cooler.supportsLowTec {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.00, execute: syncJoined)
            } else {
                syncJoined()
            }
        }

        // Re-push this cooler's LED state once the link has settled.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.ble.coolerInfo(id: cooler.id)?.isConnected == true else { return }
            self.lastWrittenAutoLedColor[cooler.id] = nil
            self.lastWrittenAutoLedTime[cooler.id] = nil
            self.pushLedForCooler(id: cooler.id, force: true)
        }
    }

    func bleManager(_ manager: CoolerBLEManager, didReceive telemetry: CoolerTelemetry) {
        self.telemetry = telemetry
        lastTelemetryAt = Date().timeIntervalSince1970
        evaluateHotSideProtectors()
        refresh()
        writeProbeSnapshot()
    }

    func bleManager(_ manager: CoolerBLEManager, didChangeMountAttached attached: Bool) {
        mountAttached = attached
        refresh()
        writeProbeSnapshot()
    }

    func bleManagerDidChangeSettings(_ manager: CoolerBLEManager) {
        self.telemetry = manager.primaryTelemetry
        refresh()
        writeProbeSnapshot()
    }
}
