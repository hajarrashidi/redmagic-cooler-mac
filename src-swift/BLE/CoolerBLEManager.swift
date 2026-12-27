import Foundation
import CoreBluetooth

/// Callbacks from `CoolerBLEManager`. All are delivered on the main queue.
///
/// Every method has a default no-op implementation, so a conformer only
/// implements the events it cares about.
protocol CoolerBLEManagerDelegate: AnyObject {
    func bleManager(_ manager: CoolerBLEManager, didChangePhase phase: ConnectionPhase)
    func bleManager(_ manager: CoolerBLEManager, didChangeConnected isConnected: Bool)
    /// Fired whenever an individual cooler finishes characteristic discovery and becomes ready
    /// (including when a 2nd/3rd cooler joins in Multi-Cooler mode).
    func bleManager(_ manager: CoolerBLEManager, didConnectCooler cooler: CoolerBLEManager.ConnectedCoolerInfo)
    func bleManager(_ manager: CoolerBLEManager, didReceive telemetry: CoolerTelemetry)
    func bleManager(_ manager: CoolerBLEManager, didChangeMountAttached attached: Bool)
    /// The cached mode/fan/multi-cooler state changed, whether from our own write or a
    /// read-back from a device.
    func bleManagerDidChangeSettings(_ manager: CoolerBLEManager)
    /// Supported coolers were found and the user needs to pick one. Selection
    /// is always explicit, even when discovery finds only one device.
    func bleManager(_ manager: CoolerBLEManager,
                    needsDeviceSelection devices: [CoolerBLEManager.DiscoveredDevice])
}

extension CoolerBLEManagerDelegate {
    func bleManager(_ manager: CoolerBLEManager, didChangePhase phase: ConnectionPhase) {}
    func bleManager(_ manager: CoolerBLEManager, didChangeConnected isConnected: Bool) {}
    func bleManager(_ manager: CoolerBLEManager, didConnectCooler cooler: CoolerBLEManager.ConnectedCoolerInfo) {}
    func bleManager(_ manager: CoolerBLEManager, didReceive telemetry: CoolerTelemetry) {}
    func bleManager(_ manager: CoolerBLEManager, didChangeMountAttached attached: Bool) {}
    func bleManagerDidChangeSettings(_ manager: CoolerBLEManager) {}
    func bleManager(_ manager: CoolerBLEManager,
                    needsDeviceSelection devices: [CoolerBLEManager.DiscoveredDevice]) {}
}

/// Owns one or more simultaneous Bluetooth links to supported coolers: discovery,
/// connection lifecycle, per-device hardware drivers, fan-out writes, and telemetry decoding.
///
/// ### Single vs. Multi-Cooler Mode
/// - **Single mode (default, `isMultiCoolerEnabled == false`):** manages one active cooler at a time,
///   preserving exact legacy behavior (`Change Device…` replaces the single cooler).
/// - **Multi-Cooler mode (`isMultiCoolerEnabled == true`):** manages 2+ simultaneous `CoolerSession`
///   instances in parallel on CoreBluetooth (e.g. Black Shark 6 Max + REDMAGIC 5 Pro), each with its
///   own isolated `CoolerDriver`, independent reconnect backoff, and synchronized fan-out of cooling,
///   Safety Governor cutoff, and LED commands.
final class CoolerBLEManager: NSObject {

    struct SavedCoolerRecord: Codable, Equatable {
        let uuid: String
        let profileId: String
    }

    struct ConnectedCoolerInfo: Equatable {
        let id: UUID
        let name: String
        let profile: DeviceProfile
        let phase: ConnectionPhase
        let mode: CoolingMode
        let fanPercent: UInt8
        let telemetry: CoolerTelemetry?
        let lowTecEnabled: Bool?
        let mountAttached: Bool?
        let supportsLowTec: Bool
        let supportsNativeOverclock: Bool

        init(id: UUID,
             name: String,
             profile: DeviceProfile,
             phase: ConnectionPhase,
             mode: CoolingMode,
             fanPercent: UInt8,
             telemetry: CoolerTelemetry?,
             lowTecEnabled: Bool?,
             mountAttached: Bool?,
             supportsLowTec: Bool,
             supportsNativeOverclock: Bool = false) {
            self.id = id
            self.name = name
            self.profile = profile
            self.phase = phase
            self.mode = mode
            self.fanPercent = fanPercent
            self.telemetry = telemetry
            self.lowTecEnabled = lowTecEnabled
            self.mountAttached = mountAttached
            self.supportsLowTec = supportsLowTec
            self.supportsNativeOverclock = supportsNativeOverclock
        }

        var isConnected: Bool { phase.isConnected }
    }

    struct DiscoveredDevice {

        enum Support {
            /// A registered profile matched by name / advertisement. Drivable.
            case supported(DeviceProfile)
            /// Recognisably a vendor cooler, but no profile matches.
            case unsupported
            /// Any other named device.
            case other
        }

        let peripheral: CBPeripheral
        let name: String
        let rssi: Int
        let support: Support

        var profile: DeviceProfile? {
            guard case .supported(let profile) = support else { return nil }
            return profile
        }

        var isSupported: Bool { profile != nil }
    }

    /// Independent runtime state for one BLE cooler connection.
    private final class CoolerSession {
        let id: UUID
        var peripheral: CBPeripheral
        var profile: DeviceProfile
        var driver: CoolerDriver
        var phase: ConnectionPhase = .idle
        var mode: CoolingMode = .off
        var fanPercent: UInt8 = 0
        var telemetry: CoolerTelemetry?
        var mountAttached: Bool?
        var lowTecEnabled: Bool?
        var connectTimeoutTimer: Timer?
        var pendingReconnect: DispatchWorkItem?
        var consecutiveTimeouts = 0
        var cancellingTimedOutConnect = false
        var clearingStaleLink = false
        var userRemoved = false

        init(peripheral: CBPeripheral, profile: DeviceProfile) {
            self.id = peripheral.identifier
            self.peripheral = peripheral
            self.profile = profile
            self.driver = profile.makeDriver()
        }

        func cancelTimers() {
            connectTimeoutTimer?.invalidate()
            connectTimeoutTimer = nil
            pendingReconnect?.cancel()
            pendingReconnect = nil
        }

        var info: ConnectedCoolerInfo {
            ConnectedCoolerInfo(
                id: id,
                name: peripheral.name ?? profile.modelName,
                profile: profile,
                phase: phase,
                mode: mode,
                fanPercent: fanPercent,
                telemetry: telemetry,
                lowTecEnabled: lowTecEnabled,
                mountAttached: mountAttached,
                supportsLowTec: driver.supportsLowTec,
                supportsNativeOverclock: driver.supportsNativeOverclock
            )
        }
    }

    weak var delegate: CoolerBLEManagerDelegate?

    // ── Observable aggregate state ───────────────────────────────────────────

    private(set) var phase: ConnectionPhase = .idle
    /// True while a BLE discovery scan is actively running (including additive scans in Multi-Cooler mode).
    private(set) var isScanning: Bool = false

    /// True if at least one cooler session is fully linked (`.ready`).
    var isConnected: Bool {
        sessions.values.contains { $0.phase.isConnected }
    }

    /// Number of currently ready (connected) coolers.
    var connectedCount: Int {
        sessions.values.filter { $0.phase.isConnected }.count
    }

    /// Primary cooler profile (preferring the first connected session, then first tracked session).
    var profile: DeviceProfile? {
        orderedSessions.first(where: { $0.phase.isConnected })?.profile
            ?? orderedSessions.first?.profile
    }

    /// All currently tracked sessions (connected or reconnecting), in deterministic order.
    var trackedCoolers: [ConnectedCoolerInfo] {
        orderedSessions.map(\.info)
    }

    /// All currently connected (`.ready`) coolers, in deterministic order.
    var connectedCoolers: [ConnectedCoolerInfo] {
        orderedSessions.filter { $0.phase.isConnected }.map(\.info)
    }

    /// Identifiers of coolers already connected or actively connecting (used to badge rows in DevicePickerView).
    var activePeripheralIDs: Set<UUID> {
        Set(sessions.values.filter { !$0.userRemoved && ($0.phase.isConnected || $0.phase.isBusy) }.map(\.id))
    }

    /// Preferred telemetry reading across connected coolers (prefers any cooler reporting live telemetry/watts).
    var primaryTelemetry: CoolerTelemetry? {
        let ready = orderedSessions.filter { $0.phase.isConnected }
        return ready.first(where: { $0.telemetry?.watts != nil })?.telemetry
            ?? ready.first(where: { $0.telemetry != nil })?.telemetry
    }

    /// Returns live info for a specific connected/tracked cooler by UUID.
    func coolerInfo(id: UUID) -> ConnectedCoolerInfo? {
        sessions[id]?.info
    }

    /// True if any connected cooler reports a USB-PD voltage tier below 12V (< 30W).
    var anyInsufficientPower: Bool {
        orderedSessions.contains { session in
            guard session.phase.isConnected, let vin = session.telemetry?.inputVoltsTier else { return false }
            return vin > 0 && vin < 12
        }
    }

    /// True if any currently connected cooler is actively cooling (`mode.isOn`).
    var anyCoolerOn: Bool {
        orderedSessions.contains { $0.phase.isConnected && $0.mode.isOn }
    }

    /// Last known device state. Updated both by our writes (optimistically) and by read-backs.
    private(set) var mode: CoolingMode = .off
    private(set) var fanPercent: UInt8 = 0

    /// Whether Multi-Cooler simultaneous mode (2+ coolers) is enabled.
    private(set) var isMultiCoolerEnabled: Bool

    /// Whether at least one connected cooler supports hardware Low-TEC (anti-freeze) control.
    var supportsLowTec: Bool {
        sessions.values.contains { $0.phase.isConnected && $0.driver.supportsLowTec }
    }

    /// Whether at least one connected cooler supports a native firmware Overclock preset (Black Shark 6 Max).
    var supportsNativeOverclock: Bool {
        sessions.values.contains { $0.phase.isConnected && $0.driver.supportsNativeOverclock }
    }

    /// Last confirmed or commanded Low-TEC state across Low-TEC-capable connected coolers.
    var lowTecEnabled: Bool? {
        orderedSessions.first(where: { $0.phase.isConnected && $0.driver.supportsLowTec })?.lowTecEnabled
    }

    /// True while at least one peripheral holds a live — or half-open — link worth tearing down at quit.
    var hasActiveLink: Bool {
        sessions.values.contains { $0.peripheral.state != .disconnected }
    }

    var hasKnownDevice: Bool {
        !Self.loadSavedCoolers().isEmpty
    }

    /// One-shot, fired once all active peripherals have disconnected. Quit uses it
    /// to wait for a clean teardown before letting the process exit.
    var onDisconnect: (() -> Void)?

    // ── Persistence helpers (Pure & Testable) ────────────────────────────────

    /// One-time migration of the saved cooler UUID from the legacy bundle domain
    /// (`com.redmagic.cooler`). Must never run in a getter, otherwise "Change Device"
    /// immediately resurrects the old REDMAGIC UUID instead of scanning for new coolers.
    static func migrateLegacyPreferredDeviceIfNeeded(
        defaults: UserDefaults = .standard,
        legacyDefaults: UserDefaults? = UserDefaults(suiteName: "com.redmagic.cooler")
    ) {
        guard !defaults.bool(forKey: Config.Key.legacyDeviceMigrated) else { return }
        defaults.set(true, forKey: Config.Key.legacyDeviceMigrated)
        if defaults.string(forKey: Config.Key.preferredDevice) == nil,
           let legacy = legacyDefaults?.string(forKey: Config.Key.preferredDevice),
           !legacy.isEmpty {
            defaults.set(legacy, forKey: Config.Key.preferredDevice)
        }
    }

    static func loadSavedCoolers(defaults: UserDefaults = .standard) -> [SavedCoolerRecord] {
        if let data = defaults.data(forKey: Config.Key.savedMultiDevices),
           let decoded = try? JSONDecoder().decode([SavedCoolerRecord].self, from: data),
           !decoded.isEmpty {
            return deduplicated(decoded)
        }
        if let uuid = defaults.string(forKey: Config.Key.preferredDevice), !uuid.isEmpty {
            let profileId = defaults.string(forKey: Config.Key.preferredDeviceProfileId) ?? ""
            return [SavedCoolerRecord(uuid: uuid, profileId: profileId)]
        }
        return []
    }

    static func saveSavedCoolers(_ records: [SavedCoolerRecord], defaults: UserDefaults = .standard) {
        let clean = deduplicated(records)
        if clean.isEmpty {
            defaults.removeObject(forKey: Config.Key.savedMultiDevices)
            defaults.removeObject(forKey: Config.Key.preferredDevice)
            defaults.removeObject(forKey: Config.Key.preferredDeviceProfileId)
        } else {
            if let data = try? JSONEncoder().encode(clean) {
                defaults.set(data, forKey: Config.Key.savedMultiDevices)
            }
            defaults.set(clean[0].uuid, forKey: Config.Key.preferredDevice)
            if !clean[0].profileId.isEmpty {
                defaults.set(clean[0].profileId, forKey: Config.Key.preferredDeviceProfileId)
            }
        }
    }

    @discardableResult
    static func upsertSavedCooler(uuid: String,
                                  profileId: String,
                                  multiEnabled: Bool,
                                  defaults: UserDefaults = .standard) -> [SavedCoolerRecord] {
        let entry = SavedCoolerRecord(uuid: uuid, profileId: profileId)
        var records: [SavedCoolerRecord]
        if multiEnabled {
            records = loadSavedCoolers(defaults: defaults)
            if let idx = records.firstIndex(where: { $0.uuid == uuid }) {
                records[idx] = entry
            } else {
                records.append(entry)
            }
        } else {
            records = [entry]
        }
        saveSavedCoolers(records, defaults: defaults)
        return records
    }

    @discardableResult
    static func removeSavedCooler(uuid: String, defaults: UserDefaults = .standard) -> [SavedCoolerRecord] {
        let remaining = loadSavedCoolers(defaults: defaults).filter { $0.uuid != uuid }
        saveSavedCoolers(remaining, defaults: defaults)
        return remaining
    }

    private static func deduplicated(_ records: [SavedCoolerRecord]) -> [SavedCoolerRecord] {
        var seen = Set<String>()
        return records.filter { !$0.uuid.isEmpty && seen.insert($0.uuid).inserted }
    }

    // ── Internals ────────────────────────────────────────────────────────────

    private var central: CBCentralManager?
    private var sessions: [UUID: CoolerSession] = [:]
    private var sessionOrder: [UUID] = []
    private var candidates: [DiscoveredDevice] = []

    private var scanSettleTimer: Timer?
    private var connectionRequested = false
    private var rescanAfterDisconnect = false
    private var pendingRescanFallback: DispatchWorkItem?
    private var pendingForceDiscovery = false
    /// Set when `scanToAddDevice()` was triggered while at least one cooler is already connected.
    private var additiveDiscoveryActive = false

    private var orderedSessions: [CoolerSession] {
        sessionOrder.compactMap { sessions[$0] }
    }

    override init() {
        Self.migrateLegacyPreferredDeviceIfNeeded()
        self.isMultiCoolerEnabled = UserDefaults.standard.bool(forKey: Config.Key.multiCoolerEnabled)
        super.init()
    }

    // ── Permission ───────────────────────────────────────────────────────────

    enum Permission {
        case granted
        case notAsked
        case denied
    }

    var permission: Permission {
        switch CBManager.authorization {
        case .allowedAlways:  return .granted
        case .notDetermined:  return .notAsked
        default:              return .denied
        }
    }

    private func activateCentral() -> CBCentralManager {
        if let central { return central }
        EventLogger.record("BLE — activating adapter (may prompt for permission)")
        let created = CBCentralManager(delegate: self, queue: DispatchQueue.main)
        EventLogger.record("BLE — created central, delegate set to: \(type(of: created.delegate!))")
        central = created
        return created
    }

    func requestPermission() {
        _ = activateCentral()
    }

    // ── Multi-Cooler Mode Toggle ─────────────────────────────────────────────

    /// Enables or disables Multi-Cooler simultaneous mode (2+ coolers).
    /// Turning it OFF keeps the primary cooler connected and cleanly shuts down any secondary coolers.
    func setMultiCoolerEnabled(_ enabled: Bool) {
        guard isMultiCoolerEnabled != enabled else { return }
        isMultiCoolerEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Config.Key.multiCoolerEnabled)
        EventLogger.record("BLE — Multi-Cooler mode → \(enabled ? "ON" : "OFF")")

        if !enabled {
            // Keep primary (first connected, else first tracked), cleanly disconnect all secondaries.
            let primaryId = orderedSessions.first(where: { $0.phase.isConnected })?.id ?? sessionOrder.first
            let secondaries = sessionOrder.filter { $0 != primaryId }
            for id in secondaries {
                disconnectCooler(id: id)
            }
            if let primaryId, let primary = sessions[primaryId] {
                Self.saveSavedCoolers([SavedCoolerRecord(uuid: primary.id.uuidString, profileId: primary.profile.id)])
            } else {
                let firstSaved = Self.loadSavedCoolers().prefix(1)
                Self.saveSavedCoolers(Array(firstSaved))
            }
            additiveDiscoveryActive = false
        } else {
            // Persist current active/preferred device into multi-cooler store so adding #2 preserves #1.
            let records = orderedSessions.map { SavedCoolerRecord(uuid: $0.id.uuidString, profileId: $0.profile.id) }
            if !records.isEmpty {
                Self.saveSavedCoolers(records)
            }
        }
        recomputeAggregatePhase()
        delegate?.bleManagerDidChangeSettings(self)
    }

    // ── Connection lifecycle ─────────────────────────────────────────────────

    /// Whether an existing session is actively linked or mid-handshake and should
    /// not be disturbed by a reconnect trigger.
    ///
    /// `.reconnecting` only represents a backoff wait (not an active link): skip it
    /// only when a backoff timer is actually armed and the call was not an explicit
    /// user/wake retry. A `.reconnecting` session with `hasPendingReconnect == false`
    /// is stalled and must always retry immediately.
    static func shouldSkipSessionReconnect(phase: ConnectionPhase,
                                           hasPendingReconnect: Bool,
                                           userInitiated: Bool) -> Bool {
        if phase.isConnected { return true }
        switch phase {
        case .connecting, .discoveringServices, .discoveringCharacteristics:
            return true
        case .reconnecting:
            return !userInitiated && hasPendingReconnect
        default:
            return false
        }
    }

    /// Reconnects to saved cooler(s), or scans so the user can choose one when none are saved.
    func startScanning(userInitiated: Bool = false, forceDiscovery: Bool = false) {
        connectionRequested = true
        if forceDiscovery {
            pendingForceDiscovery = true
        }
        if userInitiated {
            for session in sessions.values {
                session.consecutiveTimeouts = 0
                session.cancellingTimedOutConnect = false
            }
        }

        let central = activateCentral()
        guard central.state == .poweredOn else {
            EventLogger.record("BLE — cannot scan, adapter state \(central.state.rawValue)")
            return
        }
        guard !rescanAfterDisconnect else { return }

        let discoverOnly = forceDiscovery || pendingForceDiscovery
        pendingForceDiscovery = false

        if !discoverOnly {
            let savedAll = Self.loadSavedCoolers()
            let targets = isMultiCoolerEnabled ? savedAll : Array(savedAll.prefix(1))
            var initiatedAny = false

            for record in targets {
                guard let uuid = UUID(uuidString: record.uuid),
                      let known = central.retrievePeripherals(withIdentifiers: [uuid]).first else {
                    continue
                }
                guard let matchedProfile = resolveProfile(for: known, savedProfileId: record.profileId) else {
                    continue
                }
                if let existing = sessions[uuid],
                   Self.shouldSkipSessionReconnect(phase: existing.phase,
                                                   hasPendingReconnect: existing.pendingReconnect != nil,
                                                   userInitiated: userInitiated) {
                    initiatedAny = true
                    continue
                }
                let session = registerSession(peripheral: known, profile: matchedProfile)
                initiateSessionConnect(session, central: central)
                initiatedAny = true
            }

            if initiatedAny {
                recomputeAggregatePhase()
                return
            }
        }

        beginDiscoveryScan(central: central, additive: false)
    }

    /// Kicks immediate reconnection for any disconnected saved cooler after Mac wake.
    /// Connected sessions are left undisturbed; stalled/backing-off sessions retry now.
    func resumeAfterWake() {
        guard hasKnownDevice else { return }
        startScanning(userInitiated: true)
    }

    /// Starts a BLE discovery scan to add another simultaneous cooler without dropping active links.
    func scanToAddDevice() {
        guard isMultiCoolerEnabled else {
            resetForRescan()
            startScanning(userInitiated: true, forceDiscovery: true)
            return
        }
        connectionRequested = true
        let central = activateCentral()
        guard central.state == .poweredOn else {
            EventLogger.record("BLE — cannot scan to add cooler, adapter state \(central.state.rawValue)")
            return
        }
        beginDiscoveryScan(central: central, additive: true)
    }

    /// Stops an in-progress additive scan without affecting connected coolers.
    func cancelDiscoveryScan() {
        guard isScanning else { return }
        central?.stopScan()
        scanSettleTimer?.invalidate()
        scanSettleTimer = nil
        isScanning = false
        additiveDiscoveryActive = false
        recomputeAggregatePhase()
    }

    private func beginDiscoveryScan(central: CBCentralManager, additive: Bool) {
        candidates = []
        additiveDiscoveryActive = additive
        isScanning = true
        EventLogger.record(additive
            ? "BLE — scanning to add another simultaneous cooler"
            : "BLE — scanning for device selection")
        recomputeAggregatePhase()
        central.scanForPeripherals(withServices: nil, options: nil)
        armScanSettleTimer()
    }

    private func resolveProfile(for peripheral: CBPeripheral, savedProfileId: String) -> DeviceProfile? {
        if !savedProfileId.isEmpty,
           let matched = DeviceProfile.all.first(where: { $0.id == savedProfileId }) {
            return matched
        }
        if let name = peripheral.name,
           let matched = DeviceProfile.matching(deviceName: name) {
            return matched
        }
        return nil
    }

    private func registerSession(peripheral: CBPeripheral, profile: DeviceProfile) -> CoolerSession {
        if let existing = sessions[peripheral.identifier] {
            existing.peripheral = peripheral
            existing.profile = profile
            existing.userRemoved = false
            return existing
        }
        let session = CoolerSession(peripheral: peripheral, profile: profile)
        sessions[session.id] = session
        sessionOrder.append(session.id)
        return session
    }

    private func initiateSessionConnect(_ session: CoolerSession, central: CBCentralManager) {
        session.pendingReconnect?.cancel()
        session.pendingReconnect = nil
        session.userRemoved = false

        let known = session.peripheral
        if known.state == .connected || known.state == .connecting {
            EventLogger.record("BLE — clearing stale link before reconnecting (\(session.profile.modelName))")
            known.delegate = self
            session.clearingStaleLink = true
            session.phase = .reconnecting
            central.cancelPeripheralConnection(known)

            let targetId = session.id
            DispatchQueue.main.asyncAfter(deadline: .now() + Config.BLE.staleLinkClearTimeout) { [weak self] in
                guard let self, let s = self.sessions[targetId], s.clearingStaleLink else { return }
                s.clearingStaleLink = false
                self.beginConnect(session: s)
            }
            return
        }

        if session.consecutiveTimeouts == 0 {
            EventLogger.record("BLE — reconnecting to selected peripheral (\(session.profile.modelName))")
        }
        beginConnect(session: session)
    }

    /// Ends the scan after a quiet period and hands the results to the picker.
    private func armScanSettleTimer() {
        scanSettleTimer?.invalidate()
        let timer = Timer(timeInterval: Config.BLE.scanSettleWindow, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.central?.stopScan()
            self.isScanning = false
            let supportedNames = self.candidates.compactMap { $0.isSupported ? $0.name : nil }
            let unsupportedNames = self.candidates.compactMap {
                if case .unsupported = $0.support { return $0.name }
                return nil
            }
            let otherCount = self.candidates.count - supportedNames.count - unsupportedNames.count
            EventLogger.record("BLE — scan complete: \(supportedNames.count) supported [\(supportedNames.joined(separator: ", "))], \(unsupportedNames.count) unsupported [\(unsupportedNames.joined(separator: ", "))], \(otherCount) other")
            self.recomputeAggregatePhase()
            self.delegate?.bleManager(self, needsDeviceSelection: self.candidates)
        }
        RunLoop.main.add(timer, forMode: .common)
        scanSettleTimer = timer
    }

    /// Connects to a device the user picked in the device chooser.
    /// When `additive` is true (Multi-Cooler mode), existing coolers remain connected.
    func connect(to device: DiscoveredDevice, additive: Bool = false) {
        guard let chosen = device.profile else {
            EventLogger.record("BLE — refusing unsupported device \"\(device.name)\"")
            return
        }
        central?.stopScan()
        scanSettleTimer?.invalidate()
        scanSettleTimer = nil
        isScanning = false
        additiveDiscoveryActive = false
        candidates = []

        let id = device.peripheral.identifier
        if additive && isMultiCoolerEnabled {
            if let existing = sessions[id], existing.phase.isConnected || existing.phase.isBusy {
                EventLogger.record("BLE — cooler \"\(chosen.modelName)\" is already active")
                recomputeAggregatePhase()
                return
            }
        } else {
            // Single-device replacement: drop any other tracked sessions cleanly.
            for otherId in sessionOrder where otherId != id {
                teardownSession(id: otherId, sendOffFirst: false, removeSaved: false)
            }
        }

        let session = registerSession(peripheral: device.peripheral, profile: chosen)
        session.consecutiveTimeouts = 0
        session.cancellingTimedOutConnect = false
        session.driver = chosen.makeDriver()
        Self.upsertSavedCooler(uuid: id.uuidString,
                               profileId: chosen.id,
                               multiEnabled: isMultiCoolerEnabled && additive)
        beginConnect(session: session)
    }

    private func beginConnect(session: CoolerSession) {
        session.peripheral.delegate = self
        session.phase = .connecting(name: session.peripheral.name ?? session.profile.modelName)
        recomputeAggregatePhase()
        central?.connect(session.peripheral, options: nil)

        session.connectTimeoutTimer?.invalidate()
        let targetId = session.id
        let timer = Timer(timeInterval: Config.BLE.connectTimeout, repeats: false) { [weak self] _ in
            guard let self, let s = self.sessions[targetId], !s.userRemoved else { return }
            s.consecutiveTimeouts += 1
            if s.consecutiveTimeouts == 1 {
                EventLogger.record("BLE — connect timed out (\(s.profile.modelName)); continuing silent background auto-reconnect")
            }
            s.cancellingTimedOutConnect = true
            self.central?.cancelPeripheralConnection(s.peripheral)
            s.phase = .reconnecting
            self.recomputeAggregatePhase()
            self.scheduleReconnect(for: targetId)
        }
        RunLoop.main.add(timer, forMode: .common)
        session.connectTimeoutTimer = timer
    }

    /// Cleanly turns off, disconnects, and forgets one specific cooler (Multi-Cooler removal).
    func disconnectCooler(id: UUID) {
        teardownSession(id: id, sendOffFirst: true, removeSaved: true)
    }

    private func teardownSession(id: UUID, sendOffFirst: Bool, removeSaved: Bool) {
        guard let session = sessions[id] else {
            if removeSaved { Self.removeSavedCooler(uuid: id.uuidString) }
            return
        }
        session.userRemoved = true
        session.cancelTimers()
        if removeSaved {
            Self.removeSavedCooler(uuid: id.uuidString)
        }

        let wasReady = session.phase.isConnected
        if sendOffFirst && wasReady {
            EventLogger.record("BLE — turning off and removing \(session.profile.modelName)")
            session.driver.apply(mode: .off, fanPercent: 0, peripheral: session.peripheral)
            let peripheralToDrop = session.peripheral
            let driverToDrop = session.driver
            DispatchQueue.main.asyncAfter(deadline: .now() + Config.BLE.disconnectFlushDelay) { [weak self] in
                driverToDrop.disconnect()
                self?.central?.cancelPeripheralConnection(peripheralToDrop)
            }
        } else {
            session.driver.disconnect()
            if session.peripheral.state != .disconnected {
                central?.cancelPeripheralConnection(session.peripheral)
            }
        }

        sessions.removeValue(forKey: id)
        sessionOrder.removeAll { $0 == id }
        recomputeAggregatePhase()
        delegate?.bleManagerDidChangeSettings(self)
    }

    /// Drops all active links (used at app quit after off-commands flush).
    func disconnect() {
        cancelGlobalTimers()
        let activeSessions = orderedSessions
        for session in activeSessions {
            session.cancelTimers()
            session.driver.disconnect()
            if session.peripheral.state != .disconnected {
                central?.cancelPeripheralConnection(session.peripheral)
            }
        }
        if !hasActiveLink, let completion = onDisconnect {
            onDisconnect = nil
            sessions.removeAll()
            sessionOrder.removeAll()
            recomputeAggregatePhase()
            completion()
        }
    }

    /// Forgets all saved devices and clears discovery state, for "Change Device".
    func resetForRescan() {
        cancelGlobalTimers()
        central?.stopScan()
        candidates = []
        isScanning = false
        additiveDiscoveryActive = false
        pendingForceDiscovery = true

        UserDefaults.standard.set(true, forKey: Config.Key.legacyDeviceMigrated)
        Self.saveSavedCoolers([])

        let activePeripherals = orderedSessions.filter { $0.peripheral.state != .disconnected }
        for session in orderedSessions {
            session.userRemoved = true
            session.cancelTimers()
            session.driver.disconnect()
        }

        if !activePeripherals.isEmpty {
            rescanAfterDisconnect = true
            isScanning = true
            for session in activePeripherals {
                central?.cancelPeripheralConnection(session.peripheral)
            }
            sessions.removeAll()
            sessionOrder.removeAll()
            recomputeAggregatePhase()

            let fallback = DispatchWorkItem { [weak self] in
                guard let self, self.rescanAfterDisconnect else { return }
                EventLogger.record("BLE — rescan teardown fallback triggered; starting discovery scan")
                _ = self.resumeRescanIfPending()
            }
            pendingRescanFallback = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: fallback)
        } else {
            rescanAfterDisconnect = false
            sessions.removeAll()
            sessionOrder.removeAll()
            recomputeAggregatePhase()
        }
    }

    private func cancelGlobalTimers() {
        scanSettleTimer?.invalidate()
        scanSettleTimer = nil
        pendingRescanFallback?.cancel()
        pendingRescanFallback = nil
    }

    private func resumeRescanIfPending() -> Bool {
        guard rescanAfterDisconnect else { return false }
        rescanAfterDisconnect = false
        pendingRescanFallback?.cancel()
        pendingRescanFallback = nil
        sessions.removeAll()
        sessionOrder.removeAll()
        startScanning(userInitiated: true, forceDiscovery: true)
        return true
    }

    private func scheduleReconnect(for id: UUID) {
        guard let session = sessions[id], !session.userRemoved else { return }
        session.pendingReconnect?.cancel()
        let multiplier = min(Double(max(session.consecutiveTimeouts, 1)), 4.0)
        let delay = Config.BLE.reconnectDelay * multiplier
        let work = DispatchWorkItem { [weak self] in
            guard let self, let s = self.sessions[id], !s.userRemoved else { return }
            s.pendingReconnect = nil
            guard let central = self.central, central.state == .poweredOn else {
                // Bluetooth went offline while waiting; clear phase so `.poweredOn`
                // cannot mistake this session for an active reconnect.
                s.phase = .idle
                self.connectionRequested = true
                self.recomputeAggregatePhase()
                return
            }
            self.beginConnect(session: s)
        }
        session.pendingReconnect = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func recomputeAggregatePhase() {
        let newPhase: ConnectionPhase
        if let central {
            switch central.state {
            case .poweredOff, .unsupported:
                newPhase = .bluetoothOff
            case .unauthorized:
                newPhase = .bluetoothUnauthorized
            default:
                newPhase = computeSessionPhase()
            }
        } else {
            newPhase = computeSessionPhase()
        }

        let wasConnected = phase.isConnected
        let phaseChanged = (phase != newPhase)
        phase = newPhase

        if newPhase.isConnected != wasConnected {
            delegate?.bleManager(self, didChangeConnected: newPhase.isConnected)
        }
        if phaseChanged {
            delegate?.bleManager(self, didChangePhase: newPhase)
        }
    }

    private func computeSessionPhase() -> ConnectionPhase {
        if orderedSessions.contains(where: { $0.phase.isConnected }) {
            return .ready
        }
        if isScanning {
            return .scanning
        }
        if orderedSessions.contains(where: { $0.phase == .discoveringCharacteristics }) {
            return .discoveringCharacteristics
        }
        if orderedSessions.contains(where: { $0.phase == .discoveringServices }) {
            return .discoveringServices
        }
        if let connecting = orderedSessions.first(where: {
            if case .connecting = $0.phase { return true }
            return false
        }) {
            return connecting.phase
        }
        if orderedSessions.contains(where: { $0.phase == .reconnecting }) {
            return .reconnecting
        }
        return .idle
    }

    // ── Writes (Fan-out to all ready coolers) ────────────────────────────────

    func setMode(_ mode: CoolingMode) {
        apply(mode: mode, fanPercent: fanPercent)
    }

    func setFanPercent(_ percent: UInt8) {
        apply(mode: mode, fanPercent: percent)
    }

    /// Applies a mode and fan speed together across ALL connected coolers.
    func apply(mode: CoolingMode, fanPercent: UInt8) {
        self.mode = mode
        let target = mode.isOn ? min(fanPercent, 100) : 0
        self.fanPercent = target
        for session in orderedSessions where session.phase.isConnected {
            session.mode = mode
            session.fanPercent = target
            session.driver.apply(mode: mode, fanPercent: target, peripheral: session.peripheral)
        }
    }

    /// Applies a mode and fan speed to one specific connected cooler.
    func applyToCooler(id: UUID, mode: CoolingMode, fanPercent: UInt8) {
        guard let session = sessions[id], session.phase.isConnected else { return }
        let target = mode.isOn ? min(fanPercent, 100) : 0
        session.mode = mode
        session.fanPercent = target
        if connectedCount <= 1 || id == sessionOrder.first {
            self.mode = mode
            self.fanPercent = target
        }
        session.driver.apply(mode: mode, fanPercent: target, peripheral: session.peripheral)
    }

    /// Re-asserts each connected cooler's own cached mode and fan speed.
    func reassertCurrentSettings() {
        for session in orderedSessions where session.phase.isConnected {
            session.driver.apply(mode: session.mode, fanPercent: session.fanPercent, peripheral: session.peripheral)
        }
    }

    /// Writes the light characteristic across ALL connected coolers.
    func setLight(effect: UInt8, color: RGB = .black) {
        for session in orderedSessions where session.phase.isConnected {
            session.driver.setLight(effect: effect, color: color, peripheral: session.peripheral)
        }
    }

    /// Writes the light characteristic to one specific connected cooler.
    func setLightForCooler(id: UUID, effect: UInt8, color: RGB = .black) {
        guard let session = sessions[id], session.phase.isConnected else { return }
        session.driver.setLight(effect: effect, color: color, peripheral: session.peripheral)
    }

    /// Configures whether Turbo (`.max / 100%`) uses the device's native firmware Overclock preset
    /// (e.g. Black Shark 6 Max `0x01 0x00`) instead of manual peak gear (`0x04 0x05`).
    func setPreferNativeOverclock(_ enabled: Bool, forCoolerId coolerId: UUID? = nil) {
        for session in orderedSessions where session.driver.supportsNativeOverclock {
            if let coolerId, session.id != coolerId { continue }
            session.driver.setPreferNativeOverclock(enabled)
        }
    }

    /// Toggles hardware Low-TEC (anti-freeze) protection on all supporting coolers,
    /// or on a single cooler when `coolerId` is specified.
    func setLowTec(enabled: Bool, forCoolerId coolerId: UUID? = nil) {
        var applied = false
        for session in orderedSessions where session.phase.isConnected && session.driver.supportsLowTec {
            if let coolerId, session.id != coolerId { continue }
            session.lowTecEnabled = enabled
            session.driver.setLowTec(enabled: enabled, peripheral: session.peripheral)
            applied = true
        }
        if applied {
            delegate?.bleManagerDidChangeSettings(self)
        }
    }
}

// ── Central manager delegate ─────────────────────────────────────────────────

extension CoolerBLEManager: CBCentralManagerDelegate {

    /// Tears down all in-flight timers and stale `CBPeripheral` sessions when the
    /// macOS Bluetooth controller powers off (e.g. Mac sleep, manual BT toggle) or
    /// resets. CoreBluetooth invalidates peripheral handles across `.poweredOff`/
    /// `.resetting`, so keeping old `.reconnecting`/`.connecting` sessions would
    /// zombify auto-reconnect when `.poweredOn` returns.
    private func resetSessionsForAdapterOffline() {
        cancelGlobalTimers()
        isScanning = false
        additiveDiscoveryActive = false
        rescanAfterDisconnect = false
        for session in orderedSessions {
            session.cancelTimers()
            session.driver.disconnect()
            session.telemetry = nil
            session.lowTecEnabled = nil
            session.mountAttached = nil
            session.consecutiveTimeouts = 0
            session.cancellingTimedOutConnect = false
            session.clearingStaleLink = false
            session.phase = .idle
        }
        sessions.removeAll()
        sessionOrder.removeAll()
        recomputeAggregatePhase()
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        EventLogger.record("BLE — centralManagerDidUpdateState: \(central.state.rawValue)")
        switch central.state {
        case .poweredOn:
            EventLogger.record("BLE — adapter powered on")
            if connectionRequested || hasKnownDevice {
                if additiveDiscoveryActive {
                    scanToAddDevice()
                } else {
                    startScanning(forceDiscovery: pendingForceDiscovery)
                }
            } else {
                recomputeAggregatePhase()
            }
        case .poweredOff:
            EventLogger.record("BLE — adapter powered off")
            resetSessionsForAdapterOffline()
        case .resetting:
            EventLogger.record("BLE — adapter resetting")
            resetSessionsForAdapterOffline()
        case .unauthorized:
            EventLogger.record("BLE — unauthorized; grant Bluetooth access in "
                             + "System Settings → Privacy & Security → Bluetooth")
            resetSessionsForAdapterOffline()
        case .unsupported:
            EventLogger.record("BLE — unsupported on this hardware")
            resetSessionsForAdapterOffline()
        default:
            recomputeAggregatePhase()
        }

        delegate?.bleManager(self, didChangePhase: phase)
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let advertisedName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cachedName = peripheral.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawName = (advertisedName?.isEmpty == false ? advertisedName : nil)
            ?? (cachedName?.isEmpty == false ? cachedName : nil)
            ?? ""

        let support: DiscoveredDevice.Support
        let displayName: String
        if let matched = DeviceProfile.matching(deviceName: rawName, advertisementData: advertisementData) {
            support = .supported(matched)
            displayName = rawName.isEmpty ? matched.modelName : rawName
        } else {
            guard !rawName.isEmpty else { return }
            displayName = rawName
            support = DeviceProfile.looksLikeVendorDevice(deviceName: rawName) ? .unsupported : .other
        }

        let discovered = DiscoveredDevice(peripheral: peripheral,
                                          name: displayName,
                                          rssi: RSSI.intValue,
                                          support: support)

        if let existingIndex = candidates.firstIndex(where: { $0.peripheral.identifier == peripheral.identifier }) {
            let existing = candidates[existingIndex]
            let upgraded = (!existing.isSupported && discovered.isSupported)
                || (existing.name == existing.profile?.modelName && !rawName.isEmpty && rawName != existing.name)
            guard upgraded else { return }
            candidates[existingIndex] = discovered
        } else {
            candidates.append(discovered)
        }

        switch support {
        case .supported(let matched):
            EventLogger.record("BLE — found supported \"\(displayName)\" (\(matched.modelName)) at \(RSSI) dBm")
        case .unsupported:
            EventLogger.record("BLE — found unsupported vendor device \"\(displayName)\" at \(RSSI) dBm")
        case .other:
            return
        }

        armScanSettleTimer()
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard let session = sessions[peripheral.identifier], !session.userRemoved else {
            EventLogger.record("BLE — connected without an active session; disconnecting")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        let retries = session.consecutiveTimeouts
        session.consecutiveTimeouts = 0
        session.cancellingTimedOutConnect = false
        Self.upsertSavedCooler(uuid: session.id.uuidString,
                               profileId: session.profile.id,
                               multiEnabled: isMultiCoolerEnabled)
        EventLogger.record("BLE — connected to \(peripheral.name ?? session.profile.modelName)"
                         + (retries > 0 ? " (after \(retries) background retries)" : ""))
        session.phase = .discoveringServices
        recomputeAggregatePhase()
        session.driver.didConnect(peripheral: peripheral)
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        if resumeRescanIfPending() { return }
        guard let session = sessions[peripheral.identifier] else { return }
        session.connectTimeoutTimer?.invalidate()
        session.connectTimeoutTimer = nil
        session.cancellingTimedOutConnect = false
        session.driver.disconnect()
        session.telemetry = nil
        session.lowTecEnabled = nil
        session.mountAttached = nil
        EventLogger.record("BLE — connect failed (\(session.profile.modelName)): \(error?.localizedDescription ?? "unknown")")

        guard !session.userRemoved else {
            sessions.removeValue(forKey: session.id)
            sessionOrder.removeAll { $0 == session.id }
            recomputeAggregatePhase()
            return
        }

        session.phase = .reconnecting
        recomputeAggregatePhase()
        scheduleReconnect(for: session.id)
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        // Quit-time teardown: wait until every tracked peripheral is disconnected.
        if let completion = onDisconnect {
            if let session = sessions[peripheral.identifier] {
                session.cancelTimers()
                session.driver.disconnect()
                session.phase = .idle
            }
            if !hasActiveLink {
                onDisconnect = nil
                sessions.removeAll()
                sessionOrder.removeAll()
                EventLogger.record("BLE — disconnected cleanly")
                recomputeAggregatePhase()
                completion()
            }
            return
        }

        if resumeRescanIfPending() { return }

        guard let session = sessions[peripheral.identifier] else {
            recomputeAggregatePhase()
            return
        }
        session.connectTimeoutTimer?.invalidate()
        session.connectTimeoutTimer = nil
        session.driver.disconnect()
        session.telemetry = nil
        session.lowTecEnabled = nil
        session.mountAttached = nil

        let suppressLog = session.cancellingTimedOutConnect && session.consecutiveTimeouts >= 1 && error == nil
        session.cancellingTimedOutConnect = false
        if !suppressLog {
            EventLogger.record("BLE — disconnected (\(session.profile.modelName))"
                             + (error.map { ": \($0.localizedDescription)" } ?? " cleanly"))
        }

        if session.userRemoved {
            sessions.removeValue(forKey: session.id)
            sessionOrder.removeAll { $0 == session.id }
            recomputeAggregatePhase()
            delegate?.bleManagerDidChangeSettings(self)
            return
        }

        session.phase = .reconnecting
        recomputeAggregatePhase()

        if session.clearingStaleLink {
            session.clearingStaleLink = false
            beginConnect(session: session)
            return
        }
        scheduleReconnect(for: session.id)
    }
}

// ── Peripheral delegate ──────────────────────────────────────────────────────

extension CoolerBLEManager: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            EventLogger.record("BLE — service discovery error: \(error.localizedDescription)")
        }
        guard let session = sessions[peripheral.identifier] else { return }
        let matchedService = peripheral.services?.first(where: { $0.uuid == session.profile.serviceUUID })
            ?? peripheral.services?.first(where: {
                session.profile.brand == "Black Shark" && $0.uuid.uuidString.lowercased().contains("a0a0")
            })
        guard let service = matchedService else {
            let found = peripheral.services?.map(\.uuid.uuidString).joined(separator: ", ") ?? "none"
            EventLogger.record("BLE — expected service \(session.profile.serviceUUID.uuidString) not found (saw: \(found))")
            return
        }
        session.phase = .discoveringCharacteristics
        recomputeAggregatePhase()
        peripheral.discoverCharacteristics(nil, for: service)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let error {
            EventLogger.record("BLE — characteristic discovery error: \(error.localizedDescription)")
        }
        guard let session = sessions[peripheral.identifier],
              let discovered = service.characteristics else { return }

        let driver = session.driver
        let notifying = driver.notifyingUUIDs
        let writable = driver.writableUUIDs

        var mapped: [CBUUID: CBCharacteristic] = [:]
        for characteristic in discovered {
            let uuid = characteristic.uuid
            let uuidStr = uuid.uuidString.lowercased()
            let isRedMagic = (session.profile.brand == "REDMAGIC")
            let isNotifying = notifying.contains(uuid)
                || (!isRedMagic && (uuidStr.contains("a002") || uuidStr.contains("ffe4")
                    || uuidStr.contains("ffe2") || uuidStr.contains("36f6") || uuidStr.contains("fff2")))
            let isWritable = writable.contains(uuid)
                || uuidStr.contains("1011") || uuidStr.contains("1012") || uuidStr.contains("1013")
                || uuidStr.contains("a001") || uuidStr.contains("ffe1")
                || uuidStr.contains("36f5") || uuidStr.contains("fff1")

            // Pass every characteristic on the matched service to the driver (e.g. read-only
            // telemetry chars like 0x1014/0x1019/0x101A/0x101C/0x101D on REDMAGIC 6 Pro/8 Pro),
            // while only subscribing to notifications declared in `notifyingUUIDs`.
            if isNotifying || isWritable || isRedMagic {
                mapped[uuid] = characteristic
            }

            if isNotifying {
                EventLogger.record("BLE — subscribing to notification on \(uuid.uuidString)")
                peripheral.setNotifyValue(true, for: characteristic)
            }
        }
        driver.didDiscoverCharacteristics(characteristics: mapped, peripheral: peripheral)

        session.connectTimeoutTimer?.invalidate()
        session.connectTimeoutTimer = nil
        session.phase = .ready
        recomputeAggregatePhase()
        delegate?.bleManager(self, didConnectCooler: session.info)
        delegate?.bleManagerDidChangeSettings(self)
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        let session = sessions[peripheral.identifier]
        session?.driver.didFinishWrite(characteristic: characteristic, error: error)

        if let error {
            EventLogger.record("BLE — write error on \(characteristic.uuid.uuidString): \(error.localizedDescription)")
        } else {
            let lowerUUID = characteristic.uuid.uuidString.lowercased()
            let suppressAnimLog = (session?.driver.isAnimatingLight == true) && lowerUUID.contains("1013")
            if !suppressAnimLog {
                EventLogger.record("BLE — write confirmed on \(characteristic.uuid.uuidString)")
            }
            if lowerUUID.contains("1012") {
                peripheral.readValue(for: characteristic)
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let session = sessions[peripheral.identifier] else { return }
        let update = session.driver.handleCharacteristicUpdate(characteristic: characteristic, peripheral: peripheral)

        switch update {
        case .mode(let newMode):
            session.mode = newMode
            if connectedCount <= 1 || session.id == sessionOrder.first {
                self.mode = newMode
            }
            delegate?.bleManagerDidChangeSettings(self)

        case .fan(let newFan):
            session.fanPercent = newFan
            if connectedCount <= 1 || session.id == sessionOrder.first {
                self.fanPercent = newFan
            }
            delegate?.bleManagerDidChangeSettings(self)

        case .mountAttached(let attached):
            session.mountAttached = attached
            delegate?.bleManager(self, didChangeMountAttached: attached)

        case .telemetry(let telemetry):
            session.telemetry = telemetry
            delegate?.bleManager(self, didReceive: primaryTelemetry ?? telemetry)

        case .modeWithTelemetry(let newMode, let telemetry):
            session.mode = newMode
            if connectedCount <= 1 || session.id == sessionOrder.first {
                self.mode = newMode
            }
            session.telemetry = telemetry
            delegate?.bleManager(self, didReceive: primaryTelemetry ?? telemetry)
            delegate?.bleManagerDidChangeSettings(self)

        case .lowTec(let enabled):
            session.lowTecEnabled = enabled
            delegate?.bleManagerDidChangeSettings(self)

        case .none:
            break
        }
    }
}
