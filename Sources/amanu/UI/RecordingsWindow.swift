import AppKit

@MainActor
final class RecordingsWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, NSTextViewDelegate, NSTextFieldDelegate {
    struct RetranscriptionEngine { let id: String, title: String }
    static var retranscriptionEngines: [RetranscriptionEngine] { ((Platform.supportsAppleSiliconModels ? [("parakeet", "Parakeet")] : []) + [("whisper", "Whisper"), ("gigaam", "GigaAM"), ("assemblyai", "AssemblyAI"), ("openai", "OpenAI"), ("elevenlabs", "ElevenLabs")]).map(RetranscriptionEngine.init) }
    var onImportFiles: (([URL]) -> Void)?
    var onCancelImport: (() -> Void)?, onChooseImport: (() -> Void)?
    var onRetranscribe: ((URL) -> Void)?

    private var root: URL
    private let panel: NSWindow, table = NSTableView(), detailTabs = NSTabView(), versionSelector = NSPopUpButton()
    private let detailTitle = RecordingsWindow.label(font: .systemFont(ofSize: 16, weight: .semibold))
    private let openingLabel = RecordingsWindow.label(font: .monospacedSystemFont(ofSize: 11, weight: .regular), color: .secondaryLabelColor, truncate: .byTruncatingTail, lines: 1, id: "meeting-words")
    private let rootPath = RecordingsWindow.label(font: .systemFont(ofSize: 11), color: .secondaryLabelColor, truncate: .byTruncatingMiddle)
    private let busyLabel = RecordingsWindow.label(font: .systemFont(ofSize: 11), color: .secondaryLabelColor)
    private let finishButton = NSButton(), retranscribeButton = NSButton(), openTranscriptButton = NSButton(), copySummaryButton = NSButton(), openFolderButton = NSButton(), deleteButton = NSButton()
    private let speakersStack = SetupLayout.stack([], spacing: 6), summaryText = NSTextView(), transcriptText = NSTextView(), importStatus = MediaImportStatusView()
    private var versions: [TranscriptVersions.Version] = [], items: [SessionInventory.Item] = [], working = false, scans = 0
    private var versionSession: URL?, versionKey: String?, copyResetWorkItem: DispatchWorkItem?, scan: Task<Void, Never>?

    private var selectedVersion: TranscriptVersions.Version? { versions.indices.contains(versionSelector.indexOfSelectedItem) ? versions[versionSelector.indexOfSelectedItem] : nil }
    private var artifactDirectory: URL? { selectedVersion?.dir ?? selected?.dir }
    private var selected: SessionInventory.Item? { items.indices.contains(table.selectedRow) ? items[table.selectedRow] : nil }
    private var contextMenuItem: SessionInventory.Item? { items.indices.contains(table.clickedRow) ? items[table.clickedRow] : selected }
    private func key(_ version: TranscriptVersions.Version) -> String { version.dir.path + (version.isRequest ? "#request" : "#result") }

    init(root: URL) {
        self.root = root
        panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 700), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        panel.title = localised("Recordings", "Записи")
        panel.isReleasedWhenClosed = false
        panel.setFrameAutosaveName("amanu.recordings")
        panel.contentMinSize = NSSize(width: 860, height: 560)
        panel.contentView = buildLayout(scroll: buildTable())
        if panel.frame.origin == .zero { panel.center() }
        show(SessionInventory.scan(root: root))
    }

    var isVisible: Bool { panel.isVisible }
    var view: NSView? { panel.contentView }
    var listLines: [String] { table.tableColumns.map(\.title) + items.flatMap { item in table.tableColumns.map { Self.cell(item, column: $0.identifier.rawValue) ?? "" } } }
    func show() {
        if !panel.isVisible { Analytics.track(.artifactOpened, [.artifact: .text(Analytics.Artifact.recordingsWindow.rawValue)]) }
        reload()
        panel.makeKeyAndOrderFront(nil)
    }
    private static func label(_ text: String = "", font: NSFont? = nil, color: NSColor? = nil, truncate: NSLineBreakMode? = nil, lines: Int? = nil, id: String? = nil, wrapWidth: CGFloat? = nil) -> NSTextField {
        let field = wrapWidth == nil ? NSTextField(labelWithString: text) : NSTextField(wrappingLabelWithString: text)
        if let font { field.font = font }
        if let color { field.textColor = color }
        if let truncate { field.lineBreakMode = truncate }
        if let lines { field.maximumNumberOfLines = lines }
        if let id { field.identifier = .init(id) }
        if let wrapWidth { field.preferredMaxLayoutWidth = wrapWidth }
        return field
    }
    private static func fillStack(_ views: [NSView], spacing: CGFloat, insets: NSEdgeInsets) -> NSStackView {
        let stack = SetupLayout.stack(views, spacing: spacing)
        stack.distribution = .fill
        stack.edgeInsets = insets
        return stack
    }
    private static func makeScroll(_ doc: NSView, autohide: Bool = false, drawsBackground: Bool = false) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.documentView = doc
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = autohide
        scroll.drawsBackground = drawsBackground
        return scroll
    }
    @discardableResult private static func presentAlert(_ title: String, _ message: String, buttons: [String] = []) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        return alert.runModal()
    }
    private static func fileText(_ dir: URL, _ name: String) -> String? { try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8) }

    private func buildTable() -> NSScrollView {
        for (id, title, width) in [("when", localised("When", "Когда"), CGFloat(130)), ("meeting", localised("Meeting", "Встреча"), 250), ("transcript", localised("Transcript", "Расшифровка"), 150), ("names", localised("Names", "Имена"), 110), ("summary", localised("Summary", "Саммари"), 90)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 22
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openFolderClicked)
        let menu = NSMenu()
        menu.delegate = self
        for engine in Self.retranscriptionEngines {
            let item = NSMenuItem(title: localised("Re-transcribe with ", "Расшифровать через ") + engine.title, action: #selector(retranscribeWithEngine(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = engine.id
            menu.addItem(item)
        }
        table.menu = menu
        let scroll = Self.makeScroll(table, drawsBackground: true)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 160).isActive = true
        return scroll
    }

    private func buildLayout(scroll: NSScrollView) -> NSView {
        openingLabel.setContentCompressionResistancePriority(.init(NSLayoutConstraint.Priority.fittingSizeCompression.rawValue - 1), for: .horizontal)
        speakersStack.translatesAutoresizingMaskIntoConstraints = false
        let importButton = NSButton(), openRootButton = NSButton()
        for (button, title, action, id) in [
            (importButton, localised("Import…", "Импортировать…"), #selector(chooseImportClicked), "choose-media-import"),
            (openRootButton, localised("Open recordings folder", "Открыть папку записей"), #selector(openRootClicked), "open-recordings-folder"),
            (finishButton, localised("Finish processing", "Доделать"), #selector(finishClicked), nil),
            (retranscribeButton, localised("Re-transcribe", "Расшифровать заново"), #selector(retranscribeClicked), nil),
            (openTranscriptButton, localised("Open transcript", "Открыть расшифровку"), #selector(openTranscriptClicked), "open-transcript"),
            (copySummaryButton, localised("Copy summary", "Скопировать саммари"), #selector(copySummaryClicked), "copy-summary"),
            (openFolderButton, localised("Open folder", "Открыть папку"), #selector(openFolderClicked), nil),
            (deleteButton, localised("Delete", "Удалить"), #selector(deleteClicked), nil),
        ] as [(NSButton, String, Selector, String?)] {
            button.title = title
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
            if let id { button.identifier = .init(id) }
        }
        rootPath.stringValue = root.path
        rootPath.toolTip = root.path
        rootPath.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let toolbar = SetupLayout.stack([importButton, openRootButton, NSView(), rootPath], .horizontal, alignment: .centerY, spacing: 8)
        let processingButtons = SetupLayout.stack([finishButton, retranscribeButton, openTranscriptButton, copySummaryButton, openFolderButton, deleteButton], .horizontal, alignment: .centerY, spacing: 8)
        let detailScroll = Self.makeScroll(speakersStack)
        detailScroll.translatesAutoresizingMaskIntoConstraints = false
        let speakersContent = Self.fillStack([openingLabel, detailScroll], spacing: 8, insets: NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)), speakersPane = NSView()
        SetupLayout.pin(speakersContent, to: speakersPane)
        for (id, label, view) in [("summary", localised("Summary", "Саммари"), previewScroll(summaryText)), ("transcript", localised("Transcript", "Расшифровка"), previewScroll(transcriptText)), ("speakers", localised("Speakers", "Участники"), speakersPane)] as [(String, String, NSView)] {
            let tab = NSTabViewItem(identifier: id)
            tab.label = label
            tab.view = view
            detailTabs.addTabViewItem(tab)
        }
        versionSelector.identifier = .init("transcript-versions")
        versionSelector.target = self
        versionSelector.action = #selector(versionSelected(_:))
        versionSelector.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let detail = Self.fillStack([detailTitle, versionSelector, detailTabs, processingButtons, busyLabel], spacing: 10, insets: NSEdgeInsets(top: 10, left: 0, bottom: 0, right: 0))
        let split = NSSplitView()
        split.isVertical = false
        split.dividerStyle = .thin
        split.autosaveName = "amanu.recordings.split"
        [detailTabs, scroll, split].forEach { $0.setContentHuggingPriority(.defaultLow, for: .vertical) }
        [scroll, detail].forEach(split.addArrangedSubview)
        [0, 1].forEach { split.setHoldingPriority(.defaultLow, forSubviewAt: $0) }
        importStatus.onCancel = { [weak self] in self?.onCancelImport?() }
        let content = Self.fillStack([toolbar, importStatus, split], spacing: 10, insets: NSEdgeInsets(top: 12, left: 14, bottom: 6, right: 14)), container = MediaDropView()
        container.onFiles = { [weak self] urls in self?.onImportFiles?(urls) }
        SetupLayout.pin(content, to: container)
        NSLayoutConstraint.activate([
            toolbar.heightAnchor.constraint(equalTo: importButton.heightAnchor), processingButtons.heightAnchor.constraint(equalTo: finishButton.heightAnchor),
            detailScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100), detail.heightAnchor.constraint(greaterThanOrEqualToConstant: 260),
            speakersStack.leadingAnchor.constraint(equalTo: detailScroll.contentView.leadingAnchor, constant: 4), speakersStack.topAnchor.constraint(equalTo: detailScroll.contentView.topAnchor),
            speakersStack.trailingAnchor.constraint(equalTo: detailScroll.contentView.trailingAnchor, constant: -8),
            openingLabel.widthAnchor.constraint(equalTo: speakersContent.widthAnchor, constant: -20), detailScroll.widthAnchor.constraint(equalTo: speakersContent.widthAnchor, constant: -20),
            detailTitle.widthAnchor.constraint(equalTo: detail.widthAnchor), detailTabs.widthAnchor.constraint(equalTo: detail.widthAnchor),
            versionSelector.widthAnchor.constraint(lessThanOrEqualTo: detail.widthAnchor),
        ] + [toolbar, importStatus, split].map { $0.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -28) })
        return container
    }

    private func previewScroll(_ text: NSTextView) -> NSScrollView {
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = true
        text.delegate = self
        text.font = .systemFont(ofSize: 13)
        text.textColor = .labelColor
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 12, height: 12)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        return Self.makeScroll(text, autohide: true)
    }

    func setRoot(_ folder: URL) {
        root = folder
        rootPath.stringValue = folder.path
        rootPath.toolTip = folder.path
        table.deselectAll(nil)
        reload()
    }
    func updateImport(_ update: MediaImportCoordinator.Update) { importStatus.update(update) }
    func finishImport(_ result: MediaImportCoordinator.Result) {
        importStatus.finish(result)
        reload()
    }
    func settled() async { while let scan { await scan.value } }
    func sessionsChanged() { if panel.isVisible { reload() } }
    private func reload() {
        scans += 1
        let gen = scans, root = self.root, home = Home.current
        scan = Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) { Home.$scoped.withValue(home) { SessionInventory.scan(root: root) } }.value
            guard let self, gen == self.scans else { return }
            self.show(found)
            self.scan = nil
        }
    }
    private func show(_ found: [SessionInventory.Item]) {
        let previous = selected?.dir
        items = found
        table.reloadData()
        if let row = previous.flatMap({ dir in items.firstIndex { $0.dir == dir } }) ?? (items.isEmpty ? nil : 0) { table.selectRowIndexes([row], byExtendingSelection: false) }
        showDetail()
    }
    @objc private func versionSelected(_ sender: NSPopUpButton) {
        versionKey = selectedVersion.map(key)
        showDetail()
    }
    private func resetDetail(title: String, transcript: String = "", clearIds: Bool = false) {
        detailTitle.stringValue = title
        openingLabel.stringValue = ""
        summaryText.string = ""
        transcriptText.string = transcript
        if clearIds {
            summaryText.identifier = nil
            transcriptText.identifier = nil
        }
        updateButtons()
    }

    private func showDetail() {
        if versionSession != selected?.dir {
            versionSession = selected?.dir
            versionKey = nil
        }
        versions = selected.map { TranscriptVersions.read($0.dir) } ?? []
        versionSelector.removeAllItems()
        for (i, v) in versions.enumerated() {
            let item = NSMenuItem(title: "\(i + 1) · \(v.title)", action: nil, keyEquivalent: "")
            item.toolTip = "\(v.engine) · \(v.model) · \(v.createdAt)"
            versionSelector.menu?.addItem(item)
        }
        if let i = versions.firstIndex(where: { key($0) == versionKey }) ?? versions.lastIndex(where: { !$0.isRequest }) { versionSelector.selectItem(at: i) }
        versionSelector.isHidden = versions.count < 2
        versionKey = selectedVersion.map(key)
        for view in speakersStack.arrangedSubviews {
            speakersStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        guard let item = selected else { return resetDetail(title: items.isEmpty ? localised("No recordings yet", "Записей пока нет") : localised("Select a recording", "Выберите запись")) }
        detailTitle.stringValue = item.title ?? item.name
        let dir = artifactDirectory ?? item.dir
        if let request = selectedVersion, request.isRequest {
            let suffix = if case .failed(let reason) = request.state { "\n\n" + reason } else { "" }
            return resetDetail(title: detailTitle.stringValue, transcript: request.title + suffix, clearIds: true)
        }
        let summary = Self.fileText(dir, "summary.md")
        let stale = summary != nil && !PostProcessor.hasCurrentSummary(dir) ? localised("This summary belongs to the previous transcript.\n\n", "Это саммари предыдущей расшифровки.\n\n") : ""
        let summaryPreview = stale + (summary ?? (item.summary == .off ? localised("Summaries are off.", "Саммари выключены.") : localised("No summary yet.", "Саммари пока нет.")))
        summaryText.identifier = summary == nil ? nil : .init("meeting-words")
        summaryText.textStorage?.setAttributedString(MarkdownPreview.render(summaryPreview))
        let transcript = PostProcessor.readTranscript(dir), markdown = Self.fileText(dir, "transcript.md")
        let transcriptPreview = markdown ?? transcript?.rendered(title: item.title ?? item.name, names: SpeakerNames.read(from: dir)) ?? localised("No transcript yet.", "Расшифровки пока нет.")
        transcriptText.textStorage?.setAttributedString(MarkdownPreview.render(transcriptPreview))
        transcriptText.identifier = markdown != nil || transcript != nil ? .init("meeting-words") : nil
        [summaryText, transcriptText].forEach { $0.scrollToBeginningOfDocument(nil) }
        guard let transcript else {
            openingLabel.stringValue = item.transcript == .pending ? localised("Not transcribed yet.", "Ещё не расшифровано.") : localised("No transcript — nothing to name.", "Расшифровки нет — некому давать имена.")
            return updateButtons()
        }
        let names = SpeakerNames.read(from: dir)
        openingLabel.stringValue = SessionInventory.opening(of: transcript, names: names).replacingOccurrences(of: "\n", with: " · ")
        SessionInventory.samples(transcript: transcript, names: names).forEach { speakersStack.addArrangedSubview(speakerRow($0, in: dir)) }
        updateButtons()
    }

    private func speakerRow(_ sample: SessionInventory.Sample, in dir: URL) -> NSView {
        let label = Self.label(SpeakerNames.described(label: sample.label), font: .systemFont(ofSize: 12, weight: .medium)), field = NSTextField(string: sample.name ?? "")
        field.placeholderString = localised("name", "имя")
        field.target = self
        field.action = #selector(nameEdited(_:))
        field.delegate = self
        field.identifier = .init("\(dir.path)\n\(sample.label)")
        NSLayoutConstraint.activate([label.widthAnchor.constraint(equalToConstant: 80), field.widthAnchor.constraint(equalToConstant: 160)])
        let turns = localised("\(sample.turns) turns", "реплик: \(sample.turns)")
        let provenance = Self.label(sample.source.map { "\($0.described) · " + turns } ?? turns, font: .systemFont(ofSize: 10), color: .tertiaryLabelColor)
        let quotes = Self.label([sample.first.isEmpty ? nil : localised("first: ", "первая: ") + sample.first, sample.longest == sample.first || sample.longest.isEmpty ? nil : localised("longest: ", "самая длинная: ") + sample.longest].compactMap { $0 }.joined(separator: "\n"), font: .systemFont(ofSize: 11), color: .secondaryLabelColor, truncate: .byTruncatingTail, lines: 4, wrapWidth: 640)
        return SetupLayout.stack([SetupLayout.stack([label, field, provenance], .horizontal, alignment: .centerY, spacing: 8), quotes], spacing: 2)
    }
    private func updateButtons() {
        let item = selected, isRequest = selectedVersion?.isRequest == true
        finishButton.isEnabled = !working && (isRequest ? item?.transcript.isOutstanding ?? false : artifactDirectory.map { !PostProcessor.outstanding($0, retryingFailed: true).isEmpty } ?? (item.map { $0.isOutstanding || $0.postProcessingFailed } ?? false))
        retranscribeButton.isEnabled = !working && (item?.hasAudio ?? false)
        openTranscriptButton.isEnabled = !isRequest && (artifactDirectory.map { PostProcessor.readTranscript($0) != nil || FileManager.default.fileExists(atPath: $0.appendingPathComponent("transcript.md").path) } ?? false)
        copySummaryButton.isEnabled = !isRequest && artifactDirectory.flatMap(Self.summary(in:)) != nil
        openFolderButton.isEnabled = item != nil
        deleteButton.isEnabled = !working && item != nil
        busyLabel.isHidden = !working
        busyLabel.stringValue = working ? localised("working…", "работаю…") : ""
    }

    static func inlineRetranscribeTitle(for item: SessionInventory.Item) -> String? { if case .failed = item.transcript, item.hasAudio { localised("Re-transcribe", "Расшифровать заново") } else { nil } }
    @objc private func nameEdited(_ sender: NSTextField) {
        guard let parts = sender.identifier?.rawValue.components(separatedBy: "\n"), parts.count == 2 else { return }
        PostProcessor.rename(parts[1], to: sender.stringValue, in: URL(fileURLWithPath: parts[0]))
        reload()
    }
    enum Decision: Equatable { case finish, transcribe(clearingFirst: Bool), refuse(String), nothingOwed }
    static func decision(for item: SessionInventory.Item, policy: PostProcessor.Policy? = nil, transcriptionEnabled: Bool = Config.transcriptionEnabled()) -> Decision {
        switch PostProcessor.plan(for: item, transcriptionEnabled: transcriptionEnabled) {
        case .refuse(let why): .refuse(why.described)
        case .transcribe(let clearingFirst): .transcribe(clearingFirst: clearingFirst)
        case .finish: PostProcessor.outstanding(item.dir, policy: policy, retryingFailed: true).isEmpty ? .nothingOwed : .finish
        }
    }
    static var nothingOwedLine: String { localised("Everything that can be done here is already done.", "Всё, что можно было сделать, уже сделано.") }
    static var failedAgainLine: String { localised("It didn't work this time either. transcribe.log in the recording's folder says why.", "Снова не вышло. Почему — написано в transcribe.log в папке записи.") }
    static var deferredAgainLine: String { localised("No model could be reached just now. It will be tried again when the network is back.", "Сейчас не получилось достучаться ни до одной модели — попробую ещё раз сам, когда появится сеть.") }

    private func finishDirectory(_ dir: URL, onDone: (@MainActor (Bool) -> Void)? = nil) {
        working = true
        updateButtons()
        Task {
            let work = await PostProcessor.finish(dir, retryingFailed: true)
            working = false
            reload()
            onDone?(work.isEmpty)
        }
    }
    @objc private func finishClicked() {
        guard let item = selected else { return }
        if let version = selectedVersion, !version.isRequest, version.dir != item.dir { return finishDirectory(version.dir) }
        switch Self.decision(for: item) {
        case .refuse(let why): say(why, about: item)
        case .nothingOwed: say(Self.nothingOwedLine, about: item)
        case .transcribe(let clearingFirst):
            if clearingFirst, let why = Self.retranscriptionRefusal(for: item.dir) { return say(why, about: item) }
            if clearingFirst { PostProcessor.markForRetranscription(item.dir) }
            onRetranscribe?(item.dir)
            reload()
        case .finish:
            finishDirectory(item.dir) { [weak self] empty in
                guard let self else { return }
                let after = SessionInventory.item(for: item.dir)
                if empty { say(Self.nothingDoneLine(for: item.dir), about: item) }
                else if after?.postProcessingFailed == true { say(Self.failedAgainLine, about: item) }
                else if after?.speakers == .deferred || after?.summary == .deferred { say(Self.deferredAgainLine, about: item) }
            }
        }
    }

    static func nothingDoneLine(for dir: URL) -> String {
        if let reason = Config.unreadableReason { return PostProcessor.Refusal.configUnreadable(reason).described }
        return SessionClaim.holder(dir).flatMap { $0.isAlive ? SessionClaim.Busy(session: dir.lastPathComponent, holder: $0).described : nil } ?? nothingOwedLine
    }
    static func retranscriptionRefusal(for dir: URL) -> String? {
        if let reason = Config.unreadableReason { return PostProcessor.Refusal.configUnreadable(reason).described }
        return SessionClaim.isHeld(dir) ? SessionClaim.Busy(session: dir.lastPathComponent, holder: SessionClaim.holder(dir)).described : nil
    }
    private func say(_ sentence: String, about item: SessionInventory.Item) { Self.presentAlert(item.title ?? item.name, sentence, buttons: [localised("OK", "Ладно")]) }
    private func confirm(_ title: String, _ message: String, action: String) -> Bool { Self.presentAlert(title, message, buttons: [action, localised("Cancel", "Отмена")]) == .alertFirstButtonReturn }
    private func openArtifact(_ artifact: Analytics.Artifact, url: URL) {
        Analytics.track(.artifactOpened, [.artifact: .text(artifact.rawValue)])
        NSWorkspace.shared.open(url)
    }
    @objc private func retranscribeClicked() { confirmRetranscription(item: selected, engine: nil) }
    @objc private func retranscribeWithEngine(_ sender: NSMenuItem) { confirmRetranscription(item: contextMenuItem, engine: sender.representedObject as? String) }
    @objc private func chooseImportClicked() { onChooseImport?() }
    @objc private func openRootClicked() { openArtifact(.recordingsRoot, url: root) }
    @objc private func openFolderClicked() { if let dir = selected?.dir { openArtifact(.sessionFolder, url: dir) } }

    private func confirmRetranscription(item: SessionInventory.Item?, engine: String?) {
        guard let item, item.hasAudio else { return }
        let name = item.title ?? item.name
        guard confirm(localised("Transcribe \(name) again?", "Расшифровать «\(name)» заново?"), localised("A new transcript is made from the audio. The current transcript, its speaker names and summary remain available as a separate version.", "Из звука будет сделана новая расшифровка. Нынешняя расшифровка, имена участников и саммари сохранятся отдельным вариантом."), action: localised("Transcribe again", "Расшифровать заново")) else { return }
        if let why = Self.markForRetranscription(item.dir, engine: engine) { return say(why, about: item) }
        onRetranscribe?(item.dir)
        reload()
    }
    @discardableResult static func markForRetranscription(_ dir: URL, engine: String?) -> String? {
        if let why = retranscriptionRefusal(for: dir) { return why }
        let previous = SessionState.value(dir, SessionState.Key.transcriptionEngine)
        if let engine { SessionState.update(dir, with: [SessionState.Key.transcriptionEngine: engine]) }
        guard PostProcessor.markForRetranscription(dir) else {
            if engine != nil { SessionState.update(dir, with: [SessionState.Key.transcriptionEngine: previous]) }
            return retranscriptionRefusal(for: dir) ?? nothingOwedLine
        }
        return nil
    }
    @objc private func inlineRetranscribeClicked(_ sender: NSButton) {
        guard items.indices.contains(sender.tag) else { return }
        table.selectRowIndexes(IndexSet(integer: sender.tag), byExtendingSelection: false)
        showDetail()
        retranscribeClicked()
    }
    @objc private func openTranscriptClicked() {
        guard selected != nil, let dir = artifactDirectory, selectedVersion?.isRequest != true, let file = Self.readableTranscript(in: dir) else { return }
        Self.openTranscript(file, openDefault: { NSWorkspace.shared.urlForApplication(toOpen: $0) != nil && NSWorkspace.shared.open($0) }, openTextEdit: { file in
            guard let textEdit = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") else {
                Self.presentAlert(localised("Could not open the transcript", "Не удалось открыть расшифровку"), file.path)
                return
            }
            NSWorkspace.shared.open([file], withApplicationAt: textEdit, configuration: .init()) { _, error in
                if let error { Task { @MainActor in NSAlert(error: error).runModal() } }
            }
        })
    }
    @objc private func copySummaryClicked() {
        guard selected != nil, selectedVersion?.isRequest != true, let dir = artifactDirectory, let summary = Self.summary(in: dir) else { return }
        Self.copy(summary: summary, to: .general)
        copyResetWorkItem?.cancel()
        let restoreTitle = localised("Copy summary", "Скопировать саммари")
        copySummaryButton.title = localised("Copied", "Скопировано")
        let work = DispatchWorkItem { [weak self] in self?.copySummaryButton.title = restoreTitle }
        copyResetWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }
    static func summary(in dir: URL) -> String? { fileText(dir, "summary.md").flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } }
    static func copy(summary: String, to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        let rendered = NSMutableAttributedString(attributedString: MarkdownPreview.render(summary)), full = NSRange(location: 0, length: rendered.length)
        rendered.removeAttribute(.foregroundColor, range: full)
        let rtf = try? rendered.data(from: full, documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        pasteboard.declareTypes(rtf == nil ? [.string] : [.string, .rtf], owner: nil)
        pasteboard.setString(summary, forType: .string)
        if let rtf { pasteboard.setData(rtf, forType: .rtf) }
    }
    static func readableTranscript(in dir: URL) -> URL? {
        let file = dir.appendingPathComponent("transcript.md")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        return PostProcessor.readTranscript(dir).flatMap { (try? $0.writeMarkdown(to: dir, names: SpeakerNames.read(from: dir))) != nil ? file : nil }
    }
    static func openTranscript(_ file: URL, openDefault: (URL) -> Bool, openTextEdit: (URL) -> Void) { if !openDefault(file) { openTextEdit(file) } }
    @objc private func deleteClicked() {
        guard let item = selected else { return }
        func refused() -> Bool {
            guard let why = Self.deleteRefusal(for: item.dir) else { return false }
            say(why, about: item)
            return true
        }
        let name = item.title ?? item.name
        guard !refused(), confirm(localised("Move \(name) to the Trash?", "Переместить «\(name)» в корзину?"), localised("The recording, its transcript and its summary go together.", "Запись, её расшифровка и саммари уйдут вместе."), action: localised("Move to Trash", "В корзину")), !refused() else { return }
        NSWorkspace.shared.recycle([item.dir]) { [weak self] _, error in
            Task { @MainActor [weak self] in
                if let error { NSAlert(error: error).runModal() }
                self?.reload()
            }
        }
    }
    static func deleteRefusal(for dir: URL) -> String? { SessionClaim.isHeld(dir) ? localised("amanu is working on this recording right now — transcribing or summarising it. Delete it once that has finished.", "amanu сейчас работает с этой записью — расшифровывает её или пишет саммари. Удалите её, когда это закончится.") : nil }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        if let url = (link as? URL) ?? (link as? String).flatMap(URL.init(string:)), MarkdownPreview.isSafeLink(url) { NSWorkspace.shared.open(url) }
        return true
    }
    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field.identifier != nil, (notification.userInfo?["NSTextMovement"] as? Int) != NSReturnTextMovement else { return }
        nameEdited(field)
    }
    func menuWillOpen(_ menu: NSMenu) {
        let enabled = contextMenuItem?.hasAudio == true && !working
        menu.items.forEach { $0.isEnabled = enabled }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableViewSelectionDidChange(_ notification: Notification) { showDetail() }
    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? { row < items.count ? tableColumn.flatMap { Self.cell(items[row], column: $0.identifier.rawValue) } : nil }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < items.count, let column = tableColumn?.identifier.rawValue else { return nil }
        let item = items[row], label = Self.label(Self.cell(item, column: column) ?? "", truncate: .byTruncatingTail)
        guard column == "transcript", let title = Self.inlineRetranscribeTitle(for: item) else { return label }
        let retry = NSButton(title: title, target: self, action: #selector(inlineRetranscribeClicked(_:)))
        retry.bezelStyle = .rounded
        retry.controlSize = .mini
        retry.tag = row
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        retry.setContentCompressionResistancePriority(.required, for: .horizontal)
        return SetupLayout.stack([label, retry], .horizontal, alignment: .centerY, spacing: 6)
    }
    static func cell(_ item: SessionInventory.Item, column: String) -> String? {
        switch column {
        case "when": item.started.map { SessionInventory.Item.stamp.string(from: $0) } ?? item.name
        case "meeting": (item.title ?? item.name) + (item.duration.map { localised(" · \(Int($0 / 60))m", " · \(Int($0 / 60)) мин") } ?? "")
        case "transcript": item.transcript.described + (item.engine.map { " (\($0))" } ?? "")
        case "names": item.namedSpeakers.flatMap { $0.total > 0 ? "\($0.named)/\($0.total)" : nil } ?? item.speakers.described
        case "summary": item.summary.described
        default: nil
        }
    }
}
