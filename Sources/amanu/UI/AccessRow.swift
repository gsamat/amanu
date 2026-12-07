import AppKit

@MainActor final class AccessRow: NSView, LayerTinted {
    var onAct: (() -> Void)?
    private var wantsAttention = false
    private let mark = NSImageView(), note = NSTextField(labelWithString: ""), stack = NSStackView()
    private let title: NSTextField, detail: NSTextField, button: NSButton
    private let defaultDetail: String, defaultAction: String, grantedNote: String, isOptional: Bool

    init(title: String, detail: String, action: String, grantedNote: String = localised("granted", "разрешено"), optional: Bool = false) {
        self.title = SetupLayout.title(title)
        self.detail = SetupLayout.detail(detail)
        defaultDetail = detail
        defaultAction = action
        self.grantedNote = grantedNote
        isOptional = optional
        button = NSButton(title: action, target: nil, action: nil)
        super.init(frame: .zero)
        note.font = SetupLayout.detailFont
        note.textColor = .tertiaryLabelColor
        wantsLayer = true
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.target = self
        button.action = #selector(act)
        mark.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let heading = SetupLayout.stack([self.title, note], .horizontal, alignment: .firstBaseline, spacing: 6)
        [mark, SetupLayout.stack([heading, self.detail], spacing: 2), SetupLayout.spacer(), button].forEach(stack.addArrangedSubview)
        stack.orientation = .horizontal
        stack.alignment = .top
        stack.spacing = 10
        stack.edgeInsets = SetupLayout.rowInsets
        SetupLayout.pin(stack, to: self)
        SetupLayout.fitRowHeight(stack)
    }

    required init?(coder: NSCoder) { fatalError("not used") }
    override var identifier: NSUserInterfaceItemIdentifier? { didSet { button.identifier = identifier.map { .init($0.rawValue + ".action") } } }
    func tintLayer() { layer?.backgroundColor = (wantsAttention ? NSColor.systemOrange.withAlphaComponent(0.12) : .clear).cgColor }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        retint()
    }
    @objc private func act() { onAct?() }
    func show(_ popover: NSPopover) {
        guard button.window != nil else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
    func working(_ message: String) {
        button.isEnabled = false
        detail.stringValue = message
        detail.isHidden = false
    }
    func setAttention(_ on: Bool) {
        wantsAttention = on
        retint()
        title.textColor = on ? .systemOrange : .labelColor
        detail.textColor = on ? .systemOrange : .secondaryLabelColor
        if on {
            mark.image = NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: localised("needs your attention", "требует внимания"))
            mark.contentTintColor = .systemOrange
        }
    }

    func update(_ state: SetupPermissions.State, detail override: String? = nil, note noteOverride: String? = nil, action actionTitle: String? = nil) {
        button.isEnabled = true
        detail.stringValue = override ?? defaultDetail
        detail.isHidden = (state == .granted && override == nil) || detail.stringValue.isEmpty
        stack.alignment = detail.isHidden ? .centerY : .top
        let (defaultNote, symbol, desc, tint, hideButton): (String, String, String, NSColor, Bool) = switch state {
        case .granted: (grantedNote, "checkmark.circle", localised("granted", "разрешено"), .systemGreen, actionTitle == nil)
        case .denied: ("", "exclamationmark.circle", localised("denied", "запрещено"), .systemOrange, false)
        case .notAsked, .unknown: (isOptional ? localised("optional", "не обязательно") : "", "circle.dashed", localised("not asked", "не спрашивали"), .tertiaryLabelColor, false)
        }
        note.stringValue = noteOverride ?? defaultNote
        note.isHidden = note.stringValue.isEmpty
        mark.image = NSImage(systemSymbolName: symbol, accessibilityDescription: desc)
        mark.contentTintColor = tint
        button.isHidden = hideButton
        button.title = state == .denied ? localised("Open Settings", "Открыть настройки") : (actionTitle ?? defaultAction)
        button.setAccessibilityLabel("\(button.title) — \(title.stringValue)")
    }
}
