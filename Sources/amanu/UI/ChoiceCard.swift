import AppKit

@MainActor final class ChoiceCard: NSView, LayerTinted {
    let id: String
    var onSelect: ((String) -> Void)?, onStep: ((_ offset: Int) -> Void)?
    private let radio = NSImageView(), statusLabel = SetupLayout.status()
    private let title: String, detail: String
    private var linkButton: NSButton?, changeKeyButton: NSButton?
    private var selected = false, works = false

    private(set) var status: String = "" {
        didSet {
            statusLabel.stringValue = status
            statusLabel.isHidden = status.isEmpty
            colourStatus()
        }
    }

    func report(_ text: String, good: Bool = false) {
        works = good
        status = text
    }

    private func colourStatus() { statusLabel.textColor = works ? .systemGreen : (selected ? .systemOrange : .secondaryLabelColor) }
    var isEnabled: Bool = true { didSet { alphaValue = isEnabled ? 1 : 0.45 } }

    var isSelected: Bool {
        get { selected }
        set {
            selected = newValue
            radio.image = NSImage(systemSymbolName: newValue ? "largecircle.fill.circle" : "circle", accessibilityDescription: newValue ? localised("chosen", "выбрано") : localised("not chosen", "не выбрано"))
            radio.contentTintColor = newValue ? .controlAccentColor : .tertiaryLabelColor
            layer?.borderWidth = newValue ? 1.5 : 1
            retint()
            colourStatus()
        }
    }

    init(id: String, title: String, detail: String, accessories: [NSView] = [], compact: Bool = false) {
        self.id = id
        self.title = title
        self.detail = detail
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("choice.\(id)")
        wantsLayer = true
        layer?.cornerRadius = SetupLayout.corner
        radio.symbolConfiguration = .init(pointSize: 15, weight: .regular)
        radio.widthAnchor.constraint(equalToConstant: 17).isActive = true
        isSelected = false
        let heading = SetupLayout.stack([radio, SetupLayout.title(title)], .horizontal, alignment: .firstBaseline, spacing: 7)
        let detailLabel = SetupLayout.detail(detail, lines: compact ? 1 : 4, width: 190)
        if compact { detailLabel.lineBreakMode = .byTruncatingTail }
        statusLabel.lineBreakMode = .byTruncatingMiddle
        statusLabel.isHidden = true
        let buttons = accessories.compactMap { $0 as? NSButton }
        linkButton = buttons.last { $0.bezelStyle == .inline && !Self.isChangeKey($0) }
        changeKeyButton = buttons.first(where: Self.isChangeKey)
        changeKeyButton?.isHidden = true
        let views = (compact ? [heading, detailLabel, SetupLayout.spacer(), statusLabel] : [heading, detailLabel, statusLabel]) + accessories
        let stack = SetupLayout.stack(views, compact ? .horizontal : .vertical, alignment: compact ? .centerY : .leading, spacing: compact ? 8 : 7)
        stack.edgeInsets = compact ? SetupLayout.rowInsets : SetupLayout.cardInsets
        SetupLayout.pin(stack, to: self, bottomLessOrEqual: true)
        if compact {
            SetupLayout.fitRowHeight(stack)
        } else {
            for accessory in accessories where !(accessory is NSButton) { accessory.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -20).isActive = true }
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }
    func tintLayer() { layer?.borderColor = (selected ? NSColor.controlAccentColor : NSColor.separatorColor.withAlphaComponent(0.6)).cgColor }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        retint()
    }
    func showLink(_ show: Bool) { linkButton?.isHidden = !show }
    func showChangeKey(_ show: Bool) { changeKeyButton?.isHidden = !show }
    private static func isChangeKey(_ button: NSButton) -> Bool { button.identifier?.rawValue.hasPrefix("change-key.") == true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, !isHidden, frame.contains(point) else { return nil }
        guard let hit = super.hitTest(point) else { return self }
        return hit === self || containsInteractiveControl(hit) ? hit : self
    }
    private func containsInteractiveControl(_ hit: NSView) -> Bool {
        var view: NSView? = hit
        while let current = view, current !== self {
            if current is NSButton || current is NSSegmentedControl || (current as? NSTextField)?.isEditable == true { return true }
            view = current.superview
        }
        return false
    }
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        onSelect?(id)
    }
    override var acceptsFirstResponder: Bool { isEnabled }
    override var canBecomeKeyView: Bool { isEnabled && !isHiddenOrHasHiddenAncestor }
    override var focusRingMaskBounds: NSRect { bounds }
    override func becomeFirstResponder() -> Bool {
        noteFocusRingMaskChanged()
        return super.becomeFirstResponder()
    }
    override func resignFirstResponder() -> Bool {
        noteFocusRingMaskChanged()
        return super.resignFirstResponder()
    }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: SetupLayout.corner, yRadius: SetupLayout.corner).fill() }
    override func keyDown(with event: NSEvent) {
        guard isEnabled else { return super.keyDown(with: event) }
        switch event.specialKey {
        case .carriageReturn?, .enter?: onSelect?(id)
        case .leftArrow?, .upArrow?: onStep?(-1)
        case .rightArrow?, .downArrow?: onStep?(1)
        default: if event.charactersIgnoringModifiers == " " { onSelect?(id) } else { super.keyDown(with: event) }
        }
    }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .radioButton }
    override func accessibilityLabel() -> String? { title }
    override func accessibilityValue() -> Any? { NSNumber(value: selected ? 1 : 0) }
    override func isAccessibilityEnabled() -> Bool { isEnabled }
    override func isAccessibilitySelected() -> Bool { selected }
    override func accessibilityHelp() -> String? { [detail, status].filter { !$0.isEmpty }.joined(separator: ". ") }
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onSelect?(id)
        return true
    }
}

@MainActor final class ChoiceGroup {
    private(set) var cards: [ChoiceCard] = []
    var onChange: ((String) -> Void)?
    var selected: String? { cards.first { $0.isSelected }?.id }

    func adopt(_ cards: [ChoiceCard]) {
        self.cards = cards
        for card in cards {
            card.onSelect = { [weak self] id in
                self?.select(id)
                self?.onChange?(id)
            }
            card.onStep = { [weak self, weak card] offset in
                guard let self, let card else { return }
                step(from: card, by: offset)
            }
        }
    }

    private func step(from card: ChoiceCard, by offset: Int) {
        guard var index = cards.firstIndex(where: { $0 === card }) else { return }
        index += offset
        while cards.indices.contains(index) {
            let next = cards[index]
            if next.isEnabled, !next.isHiddenOrHasHiddenAncestor {
                next.window?.makeFirstResponder(next)
                next.onSelect?(next.id)
                return
            }
            index += offset
        }
    }

    func card(_ id: String) -> ChoiceCard? { cards.first { $0.id == id } }
    func select(_ id: String?) { cards.forEach { $0.isSelected = $0.id == id } }
}
