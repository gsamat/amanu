import AppKit

@MainActor
final class StatusWindow {
    var onToggle: (() -> Void)?, onTogglePause: (() -> Void)?, onToggleAutoRecord: (() -> Void)?, onOpenFolder: (() -> Void)?, onShowRecordings: (() -> Void)?, onChooseImport: (() -> Void)?, onCancelImport: (() -> Void)?
    var onToggleLive: ((Bool) -> Void)?
    var onImportFiles: (([URL]) -> Void)?

    private let panel: NSWindow, rows: NSStackView, liveSection: NSStackView
    private let icon = NSImageView(), audioMeters = RecordingMetersView(), importStatus = MediaImportStatusView()
    private let stateLabel = NSTextField(labelWithString: localised("ready", "готов"))
    private let transcriptionLabel = StatusWindow.metaLabel(true), configProblemLabel = StatusWindow.metaLabel(true, color: .systemOrange), decisionLabel = StatusWindow.metaLabel(true), liveStatus = StatusWindow.metaLabel()
    private let toggleButton = StatusWindow.button(localised("Start recording", "Начать запись"), #selector(StatusWindow.toggleClicked))
    private let pauseButton = StatusWindow.button(localised("Pause", "Пауза"), #selector(StatusWindow.pauseClicked))
    private let autoRecordCheckbox = StatusWindow.button(localised("Record meetings automatically", "Записывать встречи автоматически"), #selector(StatusWindow.autoRecordClicked), check: true)
    private let liveCheckbox = StatusWindow.button(localised("Live transcript", "Расшифровка на лету"), #selector(StatusWindow.liveClicked), check: true)
    private let liveReveal = StatusWindow.button("", #selector(StatusWindow.liveRevealClicked), bordered: false, id: "live-reveal")
    private let liveText = NSTextView(), liveScroll = NSScrollView()
    private static let compactSize = NSSize(width: 320, height: 312), expandedHeight: CGFloat = 460
    private var liveTextVisible = false, liveRevealedAfterStop = false, heightBeforeLive: CGFloat?

    init() {
        panel = NSWindow(contentRect: NSRect(origin: .zero, size: Self.compactSize), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        panel.title = "amanu"
        panel.isReleasedWhenClosed = false
        panel.minSize = Self.compactSize
        stateLabel.font = NSFont.systemFont(ofSize: 13, weight: .medium).tabularFigures
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        pauseButton.isEnabled = false
        liveReveal.isHidden = true
        liveText.isEditable = false
        liveText.isSelectable = true
        liveText.drawsBackground = false
        liveText.font = .systemFont(ofSize: 12)
        liveText.textContainerInset = NSSize(width: 8, height: 8)
        liveText.isVerticallyResizable = true
        liveText.isHorizontallyResizable = false
        liveText.autoresizingMask = [.width]
        liveText.textContainer?.widthTracksTextView = true
        liveScroll.documentView = liveText
        liveScroll.hasVerticalScroller = true
        liveScroll.autohidesScrollers = true
        liveScroll.drawsBackground = false
        liveScroll.borderType = .bezelBorder
        liveScroll.isHidden = true
        liveSection = SetupLayout.stack([SetupLayout.stack([liveCheckbox, NSView(), liveStatus, liveReveal], .horizontal, alignment: .centerY, spacing: 8), liveScroll], spacing: 6)
        liveSection.setContentHuggingPriority(.required, for: .vertical)
        liveSection.isHidden = !Platform.supportsLocalModels
        let footerButtons = [
            (localised("Import…", "Импортировать…"), #selector(chooseImportClicked), "choose-media-import"),
            (localised("Open recordings folder", "Открыть папку записей"), #selector(openFolderClicked), nil),
            (localised("Manage recordings…", "Управление записями…"), #selector(showRecordingsClicked), nil),
        ].map { Self.button($0.0, $0.1, id: $0.2) }
        let buttons = SetupLayout.stack([toggleButton, pauseButton], .horizontal, alignment: .centerY, spacing: 8)
        buttons.distribution = .fillEqually
        rows = SetupLayout.stack([SetupLayout.stack([icon, stateLabel], .horizontal, alignment: .centerY, spacing: 6), audioMeters, configProblemLabel, transcriptionLabel, buttons, autoRecordCheckbox, decisionLabel, importStatus] + footerButtons + [liveSection], spacing: 8)
        rows.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        rows.translatesAutoresizingMaskIntoConstraints = false
        let container = MediaDropView()
        container.addSubview(rows)
        panel.contentView = container
        ([toggleButton, pauseButton, autoRecordCheckbox, liveCheckbox, liveReveal] + footerButtons).forEach { $0.target = self }
        setRevealTitle(showing: false)
        importStatus.onCancel = { [weak self] in self?.onCancelImport?() }
        container.onFiles = { [weak self] urls in self?.onImportFiles?(urls) }
        let fill = rows.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        fill.priority = .defaultLow
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 18), icon.heightAnchor.constraint(equalToConstant: 18),
            rows.topAnchor.constraint(equalTo: container.topAnchor), rows.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            rows.trailingAnchor.constraint(equalTo: container.trailingAnchor), fill,
            liveScroll.widthAnchor.constraint(equalTo: liveSection.widthAnchor), liveScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),
        ] + ([audioMeters, buttons, transcriptionLabel, configProblemLabel, decisionLabel, importStatus] + footerButtons + [liveSection]).map { $0.widthAnchor.constraint(equalTo: rows.widthAnchor, constant: -32) })
        panel.setFrameAutosaveName("amanu.status")
        if panel.frame.origin == .zero { panel.center() }
        resize(to: panel.frameRect(forContentRect: NSRect(origin: .zero, size: Self.compactSize)).height)
        update(state: .idle, elapsed: nil)
    }

    private static func metaLabel(_ hidden: Bool = false, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 11)
        label.textColor = color
        label.lineBreakMode = .byTruncatingTail
        label.isHidden = hidden
        return label
    }
    private static func button(_ title: String, _ action: Selector, check: Bool = false, bordered: Bool = true, id: String? = nil) -> NSButton {
        let b = check ? NSButton(checkboxWithTitle: title, target: nil, action: action) : NSButton(title: title, target: nil, action: action)
        if !check && bordered { b.bezelStyle = .rounded }
        if !bordered { b.isBordered = false }
        if let id { b.identifier = .init(id) }
        return b
    }

    var view: NSView? { panel.contentView }
    var rowsView: NSStackView { rows }
    var isVisible: Bool { panel.isVisible }
    var wantsAudioLevels: Bool { panel.isVisible && !panel.isMiniaturized }
    func show() { panel.orderFront(nil) }
    func hide() { panel.orderOut(nil) }
    func updateAudioLevels(mic: Float?, system: Float?) { audioMeters.update(mic: mic, system: system) }
    func updateLivePreference(enabled: Bool) { liveCheckbox.state = enabled ? .on : .off }
    func bringToFront() {
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }
    func updateImport(_ update: MediaImportCoordinator.Update) {
        if !panel.isVisible { bringToFront() }
        importStatus.update(update)
        growToFitContent()
    }
    func finishImport(_ result: MediaImportCoordinator.Result) {
        importStatus.finish(result)
        growToFitContent()
    }

    func update(state: MenuBarController.State, elapsed: String?) {
        icon.image = FeatherIcon.image(size: 18, color: FeatherIcon.color(recording: state != .idle, paused: state == .paused))
        let time = elapsed ?? "0:00"
        let (text, color, toggle, pause, canPause): (String, NSColor?, String, String, Bool) = switch state {
        case .idle: (localised("ready", "готов"), .labelColor, localised("Start recording", "Начать запись"), localised("Pause", "Пауза"), false)
        case .recording: (localised("● recording · ", "● запись · ") + time, .systemRed, localised("Stop recording", "Остановить запись"), localised("Pause", "Пауза"), true)
        case .paused: (localised("❙❙ paused · ", "❙❙ пауза · ") + time, .systemOrange, localised("Stop recording", "Остановить запись"), localised("Resume", "Продолжить"), true)
        }
        (stateLabel.stringValue, stateLabel.textColor, toggleButton.title, pauseButton.title, pauseButton.isEnabled) = (text, color, toggle, pause, canPause)
        audioMeters.setActive(state == .recording)
    }

    private func setNote(_ label: NSTextField, _ text: String?, hidden: Bool) {
        label.stringValue = text ?? ""
        label.isHidden = hidden
        growToFitContent()
    }
    func updateTranscription(_ text: String?) { setNote(transcriptionLabel, text, hidden: text?.isEmpty != false) }
    func updateConfigProblem(_ headline: String?) {
        configProblemLabel.toolTip = headline
        setNote(configProblemLabel, headline, hidden: headline == nil)
    }
    func updateAutoRecord(enabled: Bool, decision: String?) {
        autoRecordCheckbox.state = enabled ? .on : .off
        setNote(decisionLabel, decision, hidden: !enabled || decision == nil)
    }

    func updateLive(_ snapshot: LiveTranscriptionCoordinator.Snapshot) {
        if snapshot.isRecording { liveCheckbox.state = snapshot.isEnabled ? .on : .off }
        liveStatus.stringValue = switch snapshot.status {
        case .idle: ""
        case .paused: localised("off", "выключена")
        case .loading: localised("loading model…", "загружаю модель…")
        case .live: localised("on this Mac", "на этом маке")
        case .modelMissing: localised("model not downloaded", "модель не скачана")
        case .overloaded: localised("stopped — Mac couldn't keep up", "остановлена — мак не успевает")
        case .error(let message): localised("stopped — ", "остановлена — ") + message
        }
        let rendered = NSMutableAttributedString()
        for entry in snapshot.entries {
            switch entry {
            case .resumed: rendered.append(.init(string: localised("\n— live transcript resumed —\n\n", "\n— расшифровка продолжена —\n\n"), attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
            case .speech(let b):
                rendered.append(.init(string: "\(b.speaker.label)  ", attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.labelColor]))
                rendered.append(.init(string: b.text + "\n\n", attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: b.isProvisional ? NSColor.secondaryLabelColor : NSColor.labelColor]))
            }
        }
        let atBottom = (liveText.layoutManager?.usedRect(for: liveText.textContainer!).height ?? 0) - liveScroll.contentView.bounds.maxY < 24
        liveText.textStorage?.setAttributedString(rendered)
        if atBottom { liveText.scrollToEndOfDocument(nil) }
        if snapshot.isRecording { liveRevealedAfterStop = false }
        let vis = Self.liveTextVisibility(for: snapshot, revealed: liveRevealedAfterStop)
        showLiveText(vis.showsTranscript)
        liveReveal.isHidden = !vis.showsRevealLink
        growToFitContent()
    }

    struct LiveTextVisibility: Equatable, Sendable { var showsTranscript: Bool, showsRevealLink: Bool }
    nonisolated static func liveTextVisibility(for snapshot: LiveTranscriptionCoordinator.Snapshot, revealed: Bool) -> LiveTextVisibility {
        let hasText = !snapshot.entries.isEmpty
        return snapshot.isRecording ? .init(showsTranscript: hasText || snapshot.status == .loading || snapshot.status == .live, showsRevealLink: false) : .init(showsTranscript: hasText && revealed, showsRevealLink: hasText)
    }

    private func showLiveText(_ visible: Bool) {
        guard visible != liveTextVisible else { return }
        liveTextVisible = visible
        liveScroll.isHidden = !visible
        liveSection.setContentHuggingPriority(visible ? .defaultLow : .required, for: .vertical)
        setRevealTitle(showing: visible)
        panel.minSize = visible ? NSSize(width: Self.compactSize.width, height: 320) : Self.compactSize
        if visible {
            guard panel.frame.height < Self.expandedHeight else { return }
            heightBeforeLive = panel.frame.height
            resize(to: Self.expandedHeight)
        } else if let restored = heightBeforeLive {
            heightBeforeLive = nil
            if panel.frame.height > restored { resize(to: restored) }
        }
    }

    private var fittingHeight: CGFloat {
        rows.layoutSubtreeIfNeeded()
        return panel.frameRect(forContentRect: NSRect(origin: .zero, size: rows.fittingSize)).height
    }
    private func growToFitContent() { if panel.frame.height < fittingHeight { resize(to: fittingHeight) } }
    private func resize(to height: CGFloat) {
        let height = max(height, fittingHeight)
        guard height != panel.frame.height else { return }
        var frame = panel.frame
        frame.origin.y += frame.height - height
        frame.size.height = height
        panel.setFrame(frame, display: true, animate: panel.isVisible)
    }
    private func setRevealTitle(showing visible: Bool) {
        liveReveal.attributedTitle = NSAttributedString(string: visible ? localised("Hide", "Скрыть") : localised("Show transcript", "Показать"), attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.linkColor])
    }

    @objc private func toggleClicked() { onToggle?() }
    @objc private func pauseClicked() { onTogglePause?() }
    @objc private func autoRecordClicked() { onToggleAutoRecord?() }
    @objc private func liveClicked() { onToggleLive?(liveCheckbox.state == .on) }
    @objc private func liveRevealClicked() {
        liveRevealedAfterStop.toggle()
        showLiveText(liveRevealedAfterStop)
    }
    @objc private func openFolderClicked() { onOpenFolder?() }
    @objc private func showRecordingsClicked() { onShowRecordings?() }
    @objc private func chooseImportClicked() { onChooseImport?() }
}
