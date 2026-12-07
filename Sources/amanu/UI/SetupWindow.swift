import AppKit

@MainActor final class SetupWindow: NSObject, NSWindowDelegate {
    var isRecording: (() -> Bool)? { didSet { form.isRecording = isRecording } }
    var onCalendarGranted: (() -> Void)? { didSet { form.onCalendarGranted = onCalendarGranted } }
    var onFinished: (() -> Void)?
    private let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 760), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    private let form = SetupForm(), footerNote = NSTextField(labelWithString: ""), primary = NSButton(title: localised("Done", "Готово"), target: nil, action: nil)

    override init() {
        super.init()
        panel.title = localised("amanu setup", "Первая настройка amanu")
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.minSize = NSSize(width: 640, height: 460)
        panel.autorecalculatesKeyViewLoop = true
        let scroll = SetupLayout.scroller(around: form.view)
        footerNote.font = SetupLayout.detailFont
        footerNote.textColor = .secondaryLabelColor
        footerNote.lineBreakMode = .byTruncatingTail
        footerNote.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let later = NSButton(title: localised("Later", "Позже"), target: self, action: #selector(laterClicked))
        later.bezelStyle = .rounded
        primary.bezelStyle = .rounded
        primary.keyEquivalent = "\r"
        primary.target = self
        primary.action = #selector(primaryClicked)
        let footer = SetupLayout.stack([footerNote, later, primary], .horizontal, alignment: .centerY, spacing: 12)
        footer.translatesAutoresizingMaskIntoConstraints = false
        let divider = SetupLayout.hairline()
        divider.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        [scroll, divider, footer].forEach(content.addSubview)
        NSLayoutConstraint.activate([
            divider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            divider.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            footer.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 16),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
        ])
        panel.contentView = content
        panel.center()
        form.onStateChange = { [weak self] in self?.updateFooter() }
        updateFooter()
    }

    func show() {
        if !panel.isVisible { Analytics.track(.setupOpened) }
        form.reload()
        panel.makeKeyAndOrderFront(nil)
    }
    var isVisible: Bool { panel.isVisible }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        finish()
        return false
    }
    @objc private func laterClicked() { finish() }
    @objc private func primaryClicked() { if let next = form.nextAction { next() } else { finish() } }
    private func finish() {
        SetupState.markCompleted()
        form.stop()
        panel.orderOut(nil)
        onFinished?()
    }
    private func updateFooter() {
        footerNote.stringValue = form.outstandingSentence
        primary.title = form.nextActionTitle
        primary.isEnabled = !form.isDownloading
    }
}
