import AppKit

@MainActor enum SetupLayout {
    static let gutter: CGFloat = 24, sectionGap: CGFloat = 30, headerGap: CGFloat = 8, groupGap: CGFloat = 16, cardGap: CGFloat = 12, corner: CGFloat = 10, rowHeight: CGFloat = 44
    static let rowInsets = NSEdgeInsets(top: 13, left: 14, bottom: 13, right: 14), cardInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
    static let sectionFont = NSFont.systemFont(ofSize: 12, weight: .medium), titleFont = NSFont.systemFont(ofSize: 14), detailFont = NSFont.systemFont(ofSize: 12), statusFont = NSFont.systemFont(ofSize: 11)
    static var monoFont: NSFont { .monospacedSystemFont(ofSize: 13, weight: .regular) }

    static func title(_ text: String) -> NSTextField { label(text, font: titleFont) }
    static func detail(_ text: String, lines: Int = 3, width: CGFloat = 460) -> NSTextField { label(text, font: detailFont, color: .secondaryLabelColor, breakMode: .byWordWrapping, lines: lines, width: width) }
    static func status(_ text: String = "") -> NSTextField { label(text, font: statusFont, color: .secondaryLabelColor, breakMode: .byTruncatingTail) }
    static func section(_ name: String, leading: NSView? = nil, content: NSView) -> NSView {
        (leading as? NSSwitch)?.setAccessibilityLabel(name)
        let heading = stack(([leading, label(name, font: sectionFont, color: .secondaryLabelColor)] as [NSView?]).compactMap { $0 }, .horizontal, alignment: .centerY, spacing: 10)
        let s = stack([heading, content], spacing: headerGap)
        content.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
        return s
    }
    static func group(_ views: [NSView], spacing: CGFloat = groupGap) -> NSView {
        let s = stack(views, spacing: spacing)
        views.forEach { $0.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true }
        return s
    }
    static func box(_ rows: [NSView]) -> NSView {
        let s = Box()
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 0
        s.wantsLayer = true
        s.layer?.borderWidth = 1
        s.layer?.cornerRadius = corner
        s.retint()
        for (i, row) in rows.enumerated() {
            if i > 0 { s.addArrangedSubview(hairline()) }
            s.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
        }
        return s
    }
    static func spacer() -> NSView {
        let view = NSView()
        view.heightAnchor.constraint(equalToConstant: 0).isActive = true
        return view
    }
    static func scroller(around form: NSView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = form
        scroll.translatesAutoresizingMaskIntoConstraints = false
        form.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            form.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            form.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            form.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
        ])
        return scroll
    }
    static func hairline() -> NSView {
        let line = Hairline()
        line.wantsLayer = true
        line.retint()
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }
    static func row(leading: NSView? = nil, symbol: String? = nil, title: NSView, detail: NSView? = nil, trailing: [NSView] = []) -> NSView {
        var views = leading.map { [$0] } ?? []
        if let symbol {
            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.contentTintColor = .secondaryLabelColor
            icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
            views.append(icon)
        }
        let words = stack(detail.map { [title, $0] } ?? [title], spacing: 2)
        if let toggle = (leading as? NSSwitch) ?? trailing.compactMap({ $0 as? NSSwitch }).first {
            words.addGestureRecognizer(NSClickGestureRecognizer(target: toggle, action: #selector(NSSwitch.toggleFromItsLabel)))
            if let title = title as? NSTextField { toggle.setAccessibilityLabel(title.stringValue) }
            if let detail = detail as? NSTextField, !detail.stringValue.isEmpty { toggle.setAccessibilityHelp(detail.stringValue) }
        }
        let s = stack(views + [words, spacer()] + trailing, .horizontal, alignment: detail == nil ? .centerY : .top, spacing: 10)
        s.edgeInsets = rowInsets
        fitRowHeight(s)
        return s
    }
    static func fitRowHeight(_ stack: NSStackView) {
        let insets = stack.edgeInsets.top + stack.edgeInsets.bottom
        stack.arrangedSubviews.forEach { stack.heightAnchor.constraint(greaterThanOrEqualTo: $0.heightAnchor, constant: insets).isActive = true }
        stack.heightAnchor.constraint(greaterThanOrEqualToConstant: rowHeight).isActive = true
    }
    static func cards(_ views: [NSView]) -> NSView {
        let s = stack(views, .horizontal, alignment: .top, spacing: cardGap)
        s.distribution = .fillEqually
        return s
    }
    static func actionButton(_ title: String, target: AnyObject, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        return button
    }
    static func link(_ title: String, _ url: String, target: AnyObject, action: Selector) -> NSButton {
        inlineLink(title, display: "\(title) ↗", id: url, target: target, action: action)
    }
    static func inlineLink(_ title: String, display: String? = nil, id: String, target: AnyObject, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .inline
        button.isBordered = false
        button.controlSize = .small
        button.attributedTitle = NSAttributedString(string: display ?? title, attributes: [.font: statusFont, .foregroundColor: NSColor.linkColor])
        button.identifier = NSUserInterfaceItemIdentifier(id)
        return button
    }
    static func stack(_ views: [NSView], _ orientation: NSUserInterfaceLayoutOrientation = .vertical, alignment: NSLayoutConstraint.Attribute = .leading, spacing: CGFloat = 0) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = orientation
        s.alignment = alignment
        s.spacing = spacing
        return s
    }
    static func pin(_ child: NSView, to parent: NSView, bottomLessOrEqual: Bool = false) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            bottomLessOrEqual ? child.bottomAnchor.constraint(lessThanOrEqualTo: parent.bottomAnchor) : child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
        ])
    }
    private static func label(_ text: String, font: NSFont, color: NSColor? = nil, breakMode: NSLineBreakMode? = nil, lines: Int? = nil, width: CGFloat? = nil) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font
        if let color { field.textColor = color }
        if let breakMode { field.lineBreakMode = breakMode }
        if let lines { field.maximumNumberOfLines = lines }
        if let width { field.preferredMaxLayoutWidth = width }
        return field
    }
}

@MainActor final class Box: NSStackView, LayerTinted {
    func tintLayer() { layer?.borderColor = NSColor.separatorColor.cgColor }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        retint()
    }
}

@MainActor final class Hairline: NSView, LayerTinted {
    func tintLayer() { layer?.backgroundColor = NSColor.separatorColor.cgColor }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        retint()
    }
}

extension NSSwitch {
    @objc func toggleFromItsLabel() {
        guard isEnabled else { return }
        state = state == .on ? .off : .on
        sendAction(action, to: target)
    }
}

@MainActor final class FlippedStackView: NSStackView { override var isFlipped: Bool { true } }
