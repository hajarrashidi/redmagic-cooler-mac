import AppKit

/// Labelled segmented control laid out as a modern macOS menu row.
///
/// Follows Apple HIG with `.automatic` capsule styling and equal segment distribution.
class SegmentedRowView: PanelRowView {

    static let rowHeight: CGFloat = 44

    let control: NSSegmentedControl
    private let captionLabel = NSTextField(wrappingLabelWithString: "")

    init(width: CGFloat, title: String?, labels: [String], captions: [String] = []) {
        control = NSSegmentedControl(labels: labels,
                                     trackingMode: .selectOne,
                                     target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.rowHeight))

        let hPad = UIStyle.panelContentX
        let content = width - hPad * 2

        control.segmentStyle = .automatic
        control.segmentDistribution = .fillEqually
        control.selectedSegment = 0
        control.target = self
        control.action = #selector(segmentChanged)
        control.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        control.frame = NSRect(x: hPad, y: UIStyle.panelPad,
                               width: content, height: 28)
        control.autoresizingMask = .width
        addSubview(control)

        var top = UIStyle.panelPad + 28

        if !captions.isEmpty {
            captionLabel.font = UIStyle.captionFont
            captionLabel.textColor = .secondaryLabelColor
            captionLabel.preferredMaxLayoutWidth = content
            captionLabel.translatesAutoresizingMaskIntoConstraints = true
            let height = captions.map { text -> CGFloat in
                captionLabel.stringValue = text
                return ceil(captionLabel.fittingSize.height)
            }.max() ?? 0
            captionLabel.stringValue = captions[0]
            top += 4
            captionLabel.frame = NSRect(x: hPad, y: top, width: content, height: height)
            addSubview(captionLabel)
            top += height
        }

        if let title {
            top += 4
            frame.size.height = top + 14 + UIStyle.panelPad
            let header = UIStyle.sectionLabel(title)
            header.frame = NSRect(x: hPad, y: frame.height - UIStyle.panelPad - 14,
                                  width: content, height: 14)
            addSubview(header)
        } else {
            frame.size.height = top + UIStyle.panelPad
        }
    }

    func setCaption(_ text: String) {
        guard captionLabel.stringValue != text else { return }
        captionLabel.stringValue = text
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setEnabled(_ enabled: Bool) { control.isEnabled = enabled }

    @objc func segmentChanged() {}
}

/// Auto / Manual / Turbo — chooses which control loop owns the cooler.
final class ModeSwitchView: SegmentedRowView {

    var onSelect: ((AppMode) -> Void)?

    init(width: CGFloat) {
        super.init(width: width, title: nil, labels: ["Auto", "Manual", "Turbo"], captions: [])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setMode(_ mode: AppMode) {
        switch mode {
        case .auto:   control.selectedSegment = 0
        case .manual: control.selectedSegment = 1
        case .turbo:  control.selectedSegment = 2
        }
    }

    override func segmentChanged() {
        switch control.selectedSegment {
        case 0: onSelect?(.auto)
        case 1: onSelect?(.manual)
        case 2: onSelect?(.turbo)
        default: break
        }
    }
}

/// Black Shark 6 Max (BR64) Turbo sub-mode picker, shown only while Turbo is active on a 6 Max.
/// Lets the user choose between full 40W peak (`Custom Gear 5`, `0x04 0x05`) and the cooler's
/// factory default `Overclock` firmware preset (`0x01 0x00`, ~25W MCU-regulated curve).
final class TurboPresetPickerView: SegmentedRowView {

    var onSelect: ((TurboPreset) -> Void)?

    init(width: CGFloat) {
        super.init(width: width, title: "Modo Turbo (6 Max)",
                   labels: ["40W Máx (Gear 5)", "Overclock Nativo"])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setPreset(_ preset: TurboPreset) {
        control.selectedSegment = (preset == .nativeOverclock) ? 1 : 0
    }

    override func segmentChanged() {
        onSelect?(control.selectedSegment == 1 ? .nativeOverclock : .maxPower)
    }
}

/// LED effect picker.
final class LedEffectPickerView: SegmentedRowView {

    var onSelect: ((LedEffect) -> Void)?

    init(width: CGFloat) {
        super.init(width: width, title: nil,
                   labels: LedEffect.allCases.map(\.title),
                   captions: [])
        control.selectedSegment = LedEffect.auto.rawValue
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setSelected(_ effect: LedEffect) {
        control.selectedSegment = effect.rawValue
    }

    /// The native cooler "Auto" light exists only on REDMAGIC; grey it out otherwise.
    func setCoolerAutoAvailable(_ available: Bool) {
        let index = LedEffect.coolerAuto.rawValue
        if control.isEnabled(forSegment: index) != available {
            control.setEnabled(available, forSegment: index)
        }
    }

    override func segmentChanged() {
        guard let effect = LedEffect(rawValue: control.selectedSegment) else { return }
        onSelect?(effect)
    }
}

/// Breath sub-style, shown only while the Breath/Pulse effect is selected.
final class BreathStyleToggleView: SegmentedRowView {

    var onSelect: ((BreathStyle) -> Void)?

    init(width: CGFloat) {
        super.init(width: width, title: "Pulse Style",
                   labels: ["Rainbow", "Monochrome"])
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setStyle(_ style: BreathStyle) {
        control.selectedSegment = (style == .colorful) ? 0 : 1
    }

    override func segmentChanged() {
        onSelect?(control.selectedSegment == 0 ? .colorful : .monochrome)
    }
}

/// Compact hardware Low-TEC (anti-freeze) toggle for coolers that support it (e.g. Black Shark 6 Max).
final class LowTecToggleView: PanelRowView {

    var onToggle: ((Bool) -> Void)?

    static let height: CGFloat = 40

    private let titleLabel = NSTextField(labelWithString: "Low-TEC (Anti-gelo)")
    private let subtitleLabel = NSTextField(labelWithString: "Proteção interna de baixa temp.")
    private let control: NSSegmentedControl

    init(width: CGFloat) {
        control = NSSegmentedControl(labels: ["Off", "On"],
                                     trackingMode: .selectOne,
                                     target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        autoresizingMask = .width

        let hPad = UIStyle.panelContentX
        let segWidth: CGFloat = 86
        let textWidth = max(width - hPad * 2 - segWidth - 10, 60)

        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.frame = NSRect(x: hPad, y: 7, width: textWidth, height: 14)
        addSubview(titleLabel)

        subtitleLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.frame = NSRect(x: hPad, y: 22, width: textWidth, height: 12)
        addSubview(subtitleLabel)

        control.segmentStyle = .automatic
        control.segmentDistribution = .fillEqually
        control.selectedSegment = -1
        control.target = self
        control.action = #selector(segmentChanged)
        control.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        control.frame = NSRect(x: width - hPad - segWidth, y: (Self.height - 24) / 2,
                               width: segWidth, height: 24)
        control.autoresizingMask = .minXMargin
        addSubview(control)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func setState(_ enabled: Bool?) {
        switch enabled {
        case .some(false): control.selectedSegment = 0
        case .some(true):  control.selectedSegment = 1
        case .none:        control.selectedSegment = -1
        }
    }

    func setEnabled(_ enabled: Bool) {
        control.isEnabled = enabled
        alphaValue = enabled ? 1.0 : 0.6
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let pad = UIStyle.panelContentX
        NSColor.separatorColor.withAlphaComponent(0.14).setFill()
        NSRect(x: pad, y: 0, width: bounds.width - pad * 2, height: 1).fill()
    }

    @objc private func segmentChanged() {
        onToggle?(control.selectedSegment == 1)
    }
}

/// Settings toggle enabling 2+ simultaneous BLE coolers (e.g. Black Shark 6 Max + REDMAGIC 5 Pro).
final class MultiCoolerToggleView: PanelRowView {

    var onToggle: ((Bool) -> Void)?

    static let height: CGFloat = 40

    private let titleLabel = NSTextField(labelWithString: "Multi-Cooler (2+)")
    private let subtitleLabel = NSTextField(labelWithString: "Conectar vários coolers juntos")
    private let control: NSSegmentedControl

    init(width: CGFloat) {
        control = NSSegmentedControl(labels: ["Off", "On"],
                                     trackingMode: .selectOne,
                                     target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        autoresizingMask = .width

        let hPad = UIStyle.panelContentX
        let segWidth: CGFloat = 86
        let textWidth = max(width - hPad * 2 - segWidth - 10, 60)

        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.frame = NSRect(x: hPad, y: 7, width: textWidth, height: 14)
        addSubview(titleLabel)

        subtitleLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.frame = NSRect(x: hPad, y: 22, width: textWidth, height: 12)
        addSubview(subtitleLabel)

        control.segmentStyle = .automatic
        control.segmentDistribution = .fillEqually
        control.selectedSegment = 0
        control.target = self
        control.action = #selector(segmentChanged)
        control.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        control.frame = NSRect(x: width - hPad - segWidth, y: (Self.height - 24) / 2,
                               width: segWidth, height: 24)
        control.autoresizingMask = .minXMargin
        addSubview(control)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func setOn(_ enabled: Bool) {
        control.selectedSegment = enabled ? 1 : 0
    }

    func setEnabled(_ enabled: Bool) {
        control.isEnabled = enabled
        alphaValue = enabled ? 1.0 : 0.6
    }

    @objc private func segmentChanged() {
        onToggle?(control.selectedSegment == 1)
    }
}

/// Settings toggle showing the MacBook's battery glyph and percentage in the top menu bar.
final class MenuBarBatteryToggleView: PanelRowView {

    var onToggle: ((Bool) -> Void)?

    static let height: CGFloat = 40

    private let titleLabel = NSTextField(labelWithString: "Bateria na barra")
    private let subtitleLabel = NSTextField(labelWithString: "Ícone e % ao lado da temperatura")
    private let control: NSSegmentedControl

    init(width: CGFloat) {
        control = NSSegmentedControl(labels: ["Off", "On"],
                                     trackingMode: .selectOne,
                                     target: nil, action: nil)
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        autoresizingMask = .width

        let hPad = UIStyle.panelContentX
        let segWidth: CGFloat = 86
        let textWidth = max(width - hPad * 2 - segWidth - 10, 60)

        titleLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.frame = NSRect(x: hPad, y: 7, width: textWidth, height: 14)
        addSubview(titleLabel)

        subtitleLabel.font = NSFont.systemFont(ofSize: 9.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.frame = NSRect(x: hPad, y: 22, width: textWidth, height: 12)
        addSubview(subtitleLabel)

        control.segmentStyle = .automatic
        control.segmentDistribution = .fillEqually
        control.selectedSegment = 1
        control.target = self
        control.action = #selector(segmentChanged)
        control.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        control.frame = NSRect(x: width - hPad - segWidth, y: (Self.height - 24) / 2,
                               width: segWidth, height: 24)
        control.autoresizingMask = .minXMargin
        addSubview(control)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func setOn(_ enabled: Bool) {
        control.selectedSegment = enabled ? 1 : 0
    }

    func setEnabled(_ enabled: Bool) {
        control.isEnabled = enabled
        alphaValue = enabled ? 1.0 : 0.6
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let pad = UIStyle.panelContentX
        NSColor.separatorColor.withAlphaComponent(0.14).setFill()
        NSRect(x: pad, y: 0, width: bounds.width - pad * 2, height: 1).fill()
    }

    @objc private func segmentChanged() {
        onToggle?(control.selectedSegment == 1)
    }
}

/// Target selector bar shown when 2+ coolers are connected: `[ Todos | 6 Max | 5 Pro ]`.
/// Lets the user broadcast edits to all coolers or tune each cooler independently
/// without duplicating the Cooling/Light panels vertically.
final class CoolerTargetBarView: PanelRowView {

    var onSelect: ((ControlTarget) -> Void)?

    static let height: CGFloat = 46

    private let titleLabel = UIStyle.sectionLabel("Controlando")
    private let control = NSSegmentedControl(labels: ["Todos"],
                                             trackingMode: .selectOne,
                                             target: nil, action: nil)
    private var tabIDs: [UUID] = []
    private var tabLabels: [String] = []

    init(width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: Self.height))
        autoresizingMask = .width
        panelSegment = .only

        let hPad = UIStyle.panelContentX
        let content = width - hPad * 2

        titleLabel.frame = NSRect(x: hPad, y: 5, width: content, height: 12)
        addSubview(titleLabel)

        control.segmentStyle = .automatic
        control.segmentDistribution = .fillEqually
        control.selectedSegment = 0
        control.target = self
        control.action = #selector(segmentChanged)
        control.font = NSFont.systemFont(ofSize: 10.5, weight: .semibold)
        control.frame = NSRect(x: hPad, y: 19, width: content, height: 22)
        control.autoresizingMask = .width
        addSubview(control)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    func configure(coolers: [CoolerBLEManager.ConnectedCoolerInfo], selected: ControlTarget) {
        let labeled = CoolerConfigStore.tabLabels(for: coolers)
        let nextIDs = labeled.map(\.id)
        let nextLabels = ["Todos"] + labeled.map(\.label)

        if nextIDs != tabIDs || nextLabels != tabLabels {
            tabIDs = nextIDs
            tabLabels = nextLabels
            control.segmentCount = nextLabels.count
            for (idx, title) in nextLabels.enumerated() {
                control.setLabel(title, forSegment: idx)
            }
        }

        switch selected {
        case .all:
            control.selectedSegment = 0
            titleLabel.stringValue = "Controlando · Todos sincronizados"
        case .single(let id):
            if let idx = tabIDs.firstIndex(of: id) {
                control.selectedSegment = idx + 1
                titleLabel.stringValue = "Controlando · \(labeled[idx].label) (individual)"
            } else {
                control.selectedSegment = 0
                titleLabel.stringValue = "Controlando · Todos sincronizados"
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        control.isEnabled = enabled
    }

    @objc private func segmentChanged() {
        let idx = control.selectedSegment
        if idx <= 0 || idx - 1 >= tabIDs.count {
            onSelect?(.all)
        } else {
            onSelect?(.single(tabIDs[idx - 1]))
        }
    }
}
