import AppKit

/// Unified Hardware Deck (Lower Half): Cooler model, live telemetry, and animated fan.
///
/// Shares the continuous rounded panel with `StatusCardView` directly above it.
final class CoolerPanelView: PanelRowView {

    enum Note: Equatable {
        case switching
        case manualStaysOn
        case powerSwitchOff
        case insufficientPower
        case hotSideThrottled(hotC: Int, capLabel: String)
        case autoWaiting(shutoffC: Int)
        case manualTimedOut
        case safetyIntercepted(cutoffC: Double, rearmC: Double)
        case turboMax
        case turboNativeOverclock

        var text: String {
            switch self {
            case .switching:             return "Comutando modo… aguarde"
            case .manualStaysOn:         return "Modo Manual contínuo"
            case .powerSwitchOff:        return "Chave de energia desligada ou ocioso"
            case .insufficientPower:     return "Fonte < 30W — use carregador USB-PD mais forte"
            case .hotSideThrottled(let hotC, let capLabel):
                return "Hot \(hotC)°C — reduzido p/ \(capLabel) (evita corte 60°C)"
            case .autoWaiting(let shut): return "Standby: Mac abaixo de \(shut)°C"
            case .manualTimedOut:        return "Auto-off encerrou o resfriamento manual"
            case .safetyIntercepted(let cutoff, let rearm):
                return "🛡️ Corte de segurança: < \(Int(round(cutoff)))°C (retoma ≥ \(Int(round(rearm)))°C)"
            case .turboMax:
                return "Turbo Boost 100% (Proteção < 36°C ativa)"
            case .turboNativeOverclock:
                return "Overclock Nativo BR64 (Proteção < 36°C ativa)"
            }
        }

        var symbol: String {
            switch self {
            case .switching:            return "arrow.triangle.2.circlepath"
            case .manualStaysOn,
                 .manualTimedOut:       return "exclamationmark.triangle"
            case .powerSwitchOff:       return "power.circle.fill"
            case .insufficientPower:    return "bolt.trianglebadge.exclamationmark"
            case .hotSideThrottled:     return "flame.fill"
            case .autoWaiting:          return "thermometer.medium"
            case .safetyIntercepted:    return "shield.fill"
            case .turboMax:             return "bolt.fill"
            case .turboNativeOverclock: return "flame.fill"
            }
        }

        var tint: NSColor {
            switch self {
            case .switching:            return .systemBlue
            case .powerSwitchOff,
                 .insufficientPower,
                 .turboNativeOverclock: return .systemOrange
            case .hotSideThrottled(let hotC, _):
                return hotC >= Config.Safety.hotSideEmergencyEscalateC ? .systemRed : .systemOrange
            case .manualStaysOn,
                 .manualTimedOut:       return .labelColor
            case .autoWaiting:          return .secondaryLabelColor
            case .safetyIntercepted:    return .systemTeal
            case .turboMax:             return .systemRed
            }
        }
    }

    static func formatTelemetry(_ telemetry: CoolerTelemetry?) -> String? {
        guard let telemetry else { return nil }
        var parts: [String] = []
        if telemetry.hasPlateTemperature {
            // REDMAGIC coolers have no hot-side thermistor (hotC == 0): never show a fake "Hot 0°C".
            parts.append(telemetry.hotC != 0
                ? "Frio \(telemetry.coldC)°C / Hot \(telemetry.hotC)°C"
                : "Sensor \(telemetry.coldC)°C")
        }
        if let tec = telemetry.tecActive {
            parts.append(tec ? "TEC ligado" : "TEC desligado")
        }
        if let rpm = telemetry.fanRPM, rpm > 0 {
            parts.append("\(rpm) RPM")
        }
        if let watts = telemetry.watts {
            parts.append("\(watts)W")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func formatCompactCoolerSummary(_ info: CoolerBLEManager.ConnectedCoolerInfo,
                                           mode: CoolingMode,
                                           fanPercent: UInt8,
                                           appMode: AppMode? = nil,
                                           turboPreset: TurboPreset? = nil) -> String {
        let shortName = CoolerConfigStore.shortModelName(for: info.profile)
        var parts: [String] = []
        if let t = info.telemetry {
            if t.hasPlateTemperature {
                parts.append(t.hotC != 0 ? "\(t.coldC)°C/\(t.hotC)°C" : "\(t.coldC)°C")
            } else {
                parts.append(mode.isOn ? "\(fanPercent)%" : "Standby")
            }
            if let watts = t.watts {
                parts.append("\(watts)W")
            } else if let rpm = t.fanRPM, rpm > 0 {
                parts.append("\(rpm) RPM")
            }
            if let tec = t.tecActive {
                parts.append(tec ? "TEC on" : "TEC off")
            }
        } else {
            parts.append(mode.isOn ? "\(fanPercent)%" : "Standby")
        }
        if let appMode {
            switch appMode {
            case .auto:   parts.append("Auto")
            case .manual: parts.append(mode.isOn ? "Manual" : "Off")
            case .turbo:
                let isNativeOC = info.supportsNativeOverclock && (turboPreset == .nativeOverclock)
                parts.append(isNativeOC ? "Overclock" : "Turbo")
            }
        }
        return "\(shortName) · \(parts.joined(separator: " · "))"
    }

    struct ViewModel {
        var isConnected = false
        var phase: ConnectionPhase = .idle
        var deviceModelName: String?
        var connectedCoolers: [CoolerBLEManager.ConnectedCoolerInfo] = []
        var coolerAppModes: [UUID: AppMode] = [:]
        var coolerTurboPresets: [UUID: TurboPreset] = [:]
        var selectedTarget: ControlTarget = .all
        var telemetry: CoolerTelemetry?
        var mode: CoolingMode = .off
        var fanPercent: UInt8 = 0
        var statusDetail: String? = nil
        var deviceLooksPoweredOff = false
        var note: Note?
        var actionsEnabled = true
    }

    var onConnect: (() -> Void)?
    var onSelectCooler: ((UUID) -> Void)?
    var onRemoveCooler: ((UUID) -> Void)?

    private var model = ViewModel()
    private var noteSymbol: NSImage?
    private let connectButton = PillButton(title: "Connect")
    private var rowHitRects: [(id: UUID, rect: NSRect)] = []
    private var removeHitRects: [(id: UUID, rect: NSRect)] = []
    private var hoveredRowId: UUID?
    private var hoveredRemoveId: UUID?

    // ── Metrics ──────────────────────────────────────────────────────────────
    static let panelHeight: CGFloat = 66
    static let height: CGFloat = panelHeight

    private static let pad = UIStyle.panelContentX
    private static let fanSize: CGFloat = 24
    private static let titleFont = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
    private static let statusFont = NSFont.systemFont(ofSize: 10, weight: .medium)
    private static let telemetryFont = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
    private static let noteFont = NSFont.systemFont(ofSize: 9.5, weight: .medium)

    // ── Fan animation ────────────────────────────────────────────────────────
    private var fanAngle: CGFloat = 0
    private var animationTimer: Timer?
    private static let spinRatePerZone: CGFloat = 0.055
    private static let frameInterval: TimeInterval = 1.0 / 30.0

    init(width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        autoresizingMask = .width
        panelSegment = .bottom

        connectButton.onClick = { [weak self] in self?.onConnect?() }
        connectButton.autoresizingMask = .minXMargin
        addSubview(connectButton)
        layOutConnectButton()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    // ── Mouse & Connect Button ───────────────────────────────────────────────

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways],
            owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        connectButton.isHovered = !connectButton.isHidden
            && connectButton.frame.contains(pt)
        let nextRemove = removeHitRects.first(where: { $0.rect.contains(pt) })?.id
        let nextRow = (nextRemove == nil) ? rowHitRects.first(where: { $0.rect.contains(pt) })?.id : nil
        if nextRemove != hoveredRemoveId || nextRow != hoveredRowId {
            hoveredRemoveId = nextRemove
            hoveredRowId = nextRow
            needsDisplay = true
        }
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) {
        connectButton.isHovered = false
        if hoveredRemoveId != nil || hoveredRowId != nil {
            hoveredRemoveId = nil
            hoveredRowId = nil
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if !connectButton.isHidden, connectButton.frame.contains(pt) {
            connectButton.performClick()
            return
        }
        guard model.actionsEnabled else { return }
        if let hit = removeHitRects.first(where: { $0.rect.contains(pt) }) {
            onRemoveCooler?(hit.id)
        } else if let hit = rowHitRects.first(where: { $0.rect.contains(pt) }) {
            onSelectCooler?(hit.id)
        }
    }

    func update(_ model: ViewModel) {
        if model.note != self.model.note {
            noteSymbol = model.note.map {
                Self.tinted($0.symbol, size: 9, color: $0.tint)
            } ?? nil
        }
        self.model = model
        let targetHeight = Self.requiredHeight(for: model)
        if abs(frame.size.height - targetHeight) > 0.5 {
            frame.size.height = targetHeight
        }
        syncConnectButton()
        needsDisplay = true
    }

    private static func requiredHeight(for model: ViewModel) -> CGFloat {
        let multiCount = model.connectedCoolers.count
        guard model.isConnected, multiCount >= 2 else { return Self.panelHeight }
        let headerH: CGFloat = 28
        let rowsH = CGFloat(multiCount) * 18
        let noteH: CGFloat = (model.note != nil) ? 20 : 8
        return headerH + rowsH + noteH
    }

    private func syncConnectButton() {
        connectButton.isHidden = model.isConnected
        guard !model.isConnected else { return }
        connectButton.title = model.phase.connectButtonTitle
        connectButton.isEnabled = model.phase.allowsConnectAction && model.actionsEnabled
        layOutConnectButton()
    }

    private func layOutConnectButton() {
        let width = connectButton.fittingWidth
        connectButton.frame = NSRect(
            x: bounds.width - Self.pad - width,
            y: (Self.panelHeight - PillButton.height) / 2,
            width: width, height: PillButton.height)
    }

    // ── Animation ────────────────────────────────────────────────────────────

    func startAnimating() {
        guard animationTimer == nil else { return }
        let timer = Timer(timeInterval: Self.frameInterval, repeats: true) { [weak self] _ in
            guard let self, self.model.isConnected else { return }
            guard !self.model.deviceLooksPoweredOff else { return }
            let zone = self.model.mode.zone.rawValue
            guard zone > 0 else { return }
            self.fanAngle += CGFloat(zone) * Self.spinRatePerZone
            self.needsDisplay = true
        }
        RunLoop.main.add(timer, forMode: .common)
        animationTimer = timer
    }

    func stopAnimating() {
        animationTimer?.invalidate()
        animationTimer = nil
    }

    private var runningZone: CoolingMode.Zone {
        guard model.isConnected, !model.deviceLooksPoweredOff else { return .off }
        return model.mode.zone
    }

    // ── Drawing ──────────────────────────────────────────────────────────────

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        rowHitRects.removeAll()
        removeHitRects.removeAll()

        let pad = Self.pad
        let contentWidth = bounds.width - pad * 2

        // Hairline boundary with upper deck
        let divRect = NSRect(x: pad, y: 0, width: contentWidth, height: 1)
        NSColor.separatorColor.withAlphaComponent(0.12).setFill()
        divRect.fill()

        if model.isConnected && model.connectedCoolers.count >= 2 {
            drawMultiCoolerLayout(pad: pad)
            return
        }

        // 1. Device Title (y = 8)
        let nameY: CGFloat = 8
        let deviceTitle = Self.cleanDeviceName(model.deviceModelName)
        let title = UIStyle.text(deviceTitle, Self.titleFont, .labelColor)
        title.draw(at: NSPoint(x: pad, y: nameY))

        // Fan or Connect Button
        if model.isConnected {
            let fanX = bounds.width - pad - Self.fanSize
            let fanRect = NSRect(x: fanX, y: (Self.panelHeight - Self.fanSize) / 2,
                                 width: Self.fanSize, height: Self.fanSize)
            FanGlyph.draw(in: fanRect, angleRadians: fanAngle,
                          color: model.mode.isOn ? .controlAccentColor : .tertiaryLabelColor,
                          zone: runningZone)
        }

        // 2. Live Telemetry or Connection Line (y = 26)
        let connY: CGFloat = 26
        let maxConnWidth = model.isConnected ? (bounds.width - pad * 2 - Self.fanSize - 12) : (connectButton.frame.minX - pad - 8)
        if model.isConnected, let telemetryText = Self.formatTelemetry(model.telemetry) {
            UIStyle.text(telemetryText, Self.telemetryFont, .secondaryLabelColor)
                .draw(in: NSRect(x: pad, y: connY, width: max(maxConnWidth, 1), height: 15))
        } else {
            let connText = model.isConnected ? "Connected over Bluetooth" : model.phase.statusText
            let connColor = model.isConnected ? NSColor.secondaryLabelColor : phaseColor()
            let connAttr = UIStyle.text(connText, Self.statusFont, connColor)
            connAttr.draw(in: NSRect(x: pad, y: connY, width: max(maxConnWidth, 1), height: 15))
        }

        // 3. Operational State or Note Line (y = 44)
        let bottomY: CGFloat = 44
        if let note = model.note {
            var x = pad
            if let noteSymbol {
                let size = noteSymbol.size
                noteSymbol.draw(in: NSRect(x: x, y: bottomY + (13 - size.height) / 2,
                                           width: size.width, height: size.height),
                                from: .zero, operation: .sourceOver, fraction: 1,
                                respectFlipped: true, hints: nil)
                x += size.width + 5
            }
            UIStyle.text(note.text, Self.noteFont, note.tint)
                .draw(in: NSRect(x: x, y: bottomY, width: max(bounds.width - x - pad - (model.isConnected ? Self.fanSize + 8 : 0), 1), height: 14))
        } else if model.isConnected {
            let opText: String
            let opColor: NSColor
            if let detail = model.statusDetail {
                opText = detail
                opColor = model.mode.isOn ? .systemGreen : .secondaryLabelColor
            } else if model.mode.isOn {
                opText = "Ativo (\(model.fanPercent)%)"
                opColor = .systemGreen
            } else {
                opText = "Standby"
                opColor = .tertiaryLabelColor
            }
            let dot = model.mode.isOn ? "● " : "○ "
            let maxOpWidth = bounds.width - pad * 2 - Self.fanSize - 12
            UIStyle.text("\(dot)\(opText)", Self.statusFont, opColor)
                .draw(in: NSRect(x: pad, y: bottomY, width: max(maxOpWidth, 1), height: 14))
        }
    }

    private func drawMultiCoolerLayout(pad: CGFloat) {
        let count = model.connectedCoolers.count
        let headerText = "\(count) Coolers Conectados"
        UIStyle.text(headerText, Self.titleFont, .labelColor)
            .draw(at: NSPoint(x: pad, y: 8))

        let fanX = bounds.width - pad - 18
        let fanRect = NSRect(x: fanX, y: 6, width: 18, height: 18)
        FanGlyph.draw(in: fanRect, angleRadians: fanAngle,
                      color: model.mode.isOn ? .controlAccentColor : .tertiaryLabelColor,
                      zone: runningZone)

        var y: CGFloat = 28
        for cooler in model.connectedCoolers {
            let isSelected = (model.selectedTarget == .single(cooler.id))
            let isRowHovered = (hoveredRowId == cooler.id)
            let removeSize: CGFloat = 15
            let removeRect = NSRect(x: bounds.width - pad - removeSize, y: y + 0.5, width: removeSize, height: removeSize)
            let rowRect = NSRect(x: pad - 4, y: y - 1, width: bounds.width - (pad - 4) * 2, height: 17)
            rowHitRects.append((id: cooler.id, rect: NSRect(x: rowRect.minX, y: rowRect.minY,
                                                            width: max(removeRect.minX - rowRect.minX - 2, 1),
                                                            height: rowRect.height)))
            removeHitRects.append((id: cooler.id, rect: removeRect.insetBy(dx: -3, dy: -2)))

            if isSelected || isRowHovered {
                let alpha: CGFloat = isSelected ? 0.16 : 0.08
                NSColor.controlAccentColor.withAlphaComponent(alpha).setFill()
                NSBezierPath(roundedRect: rowRect, xRadius: 4, yRadius: 4).fill()
            }

            let coolerOn = cooler.mode.isOn
            let dot = coolerOn ? "● " : "○ "
            let summary = Self.formatCompactCoolerSummary(
                cooler,
                mode: cooler.mode,
                fanPercent: cooler.fanPercent,
                appMode: model.coolerAppModes[cooler.id],
                turboPreset: model.coolerTurboPresets[cooler.id]
            )

            let textWidth = max(removeRect.minX - pad - 6, 1)
            let rowColor: NSColor = isSelected ? .labelColor : (coolerOn ? .labelColor : .secondaryLabelColor)
            let attributed = NSMutableAttributedString(attributedString: UIStyle.text(
                dot,
                Self.telemetryFont,
                coolerOn ? .systemGreen : .tertiaryLabelColor
            ))
            attributed.append(UIStyle.text(summary, Self.telemetryFont, rowColor))
            attributed.draw(in: NSRect(x: pad, y: y + 1, width: textWidth, height: 14))

            let isRemoveHovered = (hoveredRemoveId == cooler.id)
            if isRemoveHovered {
                NSColor.systemRed.withAlphaComponent(0.18).setFill()
                NSBezierPath(ovalIn: removeRect).fill()
            }
            let xLabel = UIStyle.text("×", NSFont.systemFont(ofSize: 11, weight: .semibold),
                                      isRemoveHovered ? .systemRed : .tertiaryLabelColor)
            xLabel.draw(at: NSPoint(x: removeRect.midX - xLabel.size().width / 2,
                                    y: removeRect.midY - xLabel.size().height / 2 - 0.5))
            y += 18
        }

        if let note = model.note {
            let bottomY = y + 3
            var x = pad
            if let noteSymbol {
                let size = noteSymbol.size
                noteSymbol.draw(in: NSRect(x: x, y: bottomY + (13 - size.height) / 2,
                                           width: size.width, height: size.height),
                                from: .zero, operation: .sourceOver, fraction: 1,
                                respectFlipped: true, hints: nil)
                x += size.width + 5
            }
            UIStyle.text(note.text, Self.noteFont, note.tint)
                .draw(in: NSRect(x: x, y: bottomY, width: max(bounds.width - x - pad, 1), height: 14))
        }
    }

    private static func cleanDeviceName(_ raw: String?) -> String {
        guard let raw else { return "Cooler Inteligente" }
        // Format shouting device names to concise title case while preserving model & wattage
        if raw.contains("REDMAGIC") || raw.contains("RM ") {
            if raw.contains("6 Pro+") || raw.contains("6pro+") { return "REDMAGIC 6 Pro+ (40W)" }
            if raw.contains("5") { return "REDMAGIC 5 Pro (36W)" }
            if raw.contains("6") { return "REDMAGIC 6 Pro (36W)" }
            if raw.contains("8") { return "REDMAGIC Cryo 8 Pro (36W)" }
            if raw.contains("4") { return "REDMAGIC 4 Pro (27W)" }
            return "REDMAGIC Cooler"
        }
        if raw.contains("Black Shark") || raw.contains("BS ") || raw.contains("Fun Cooler") || raw.contains("FunCooler") {
            if raw.contains("6") { return "Black Shark 6 Max (40W)" }
            if raw.contains("5") { return "Black Shark 5 Pro (35W)" }
            if raw.contains("4") { return "Black Shark 4 Pro (27W)" }
            return "Black Shark MagCooler"
        }
        if raw.contains("Flydigi") {
            if raw.contains("B8X") { return "Flydigi B8X (30W)" }
            if raw.contains("B7X") { return "Flydigi B7X (27W)" }
            return "Flydigi Cooler"
        }
        return raw
    }

    private static func tinted(_ name: String, size: CGFloat, color: NSColor) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(config) else { return nil }
        return NSImage(size: base.size, flipped: false) { rect in
            color.set()
            base.draw(in: rect)
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    private func phaseColor() -> NSColor {
        switch model.phase {
        case .bluetoothOff:          return .systemRed
        case .bluetoothUnauthorized: return .systemOrange
        case .idle:                  return .tertiaryLabelColor
        default:                     return .secondaryLabelColor
        }
    }
}
