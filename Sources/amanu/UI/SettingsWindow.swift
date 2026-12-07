import AppKit

@MainActor
final class SettingsWindow: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    var isRecording: (() -> Bool)? { didSet { setup.isRecording = isRecording } }
    var onCalendarGranted: (() -> Void)? { didSet { setup.onCalendarGranted = onCalendarGranted } }

    private let panel: NSWindow, setup = SetupForm(), modelStorage = ModelStorage(), modelsBox = SetupLayout.stack([], spacing: 10)
    private let modelsTotal = SettingsWindow.smallLabel(truncate: .byTruncatingMiddle), outstanding = NSTextField(labelWithString: "")
    private let restartNotice = SettingsWindow.smallLabel(lines: 0, hidden: true)
    private let strayKeys = SettingsWindow.smallLabel(color: .systemOrange, lines: 0, hidden: true)
    private let configProblems = SettingsWindow.smallLabel(color: .systemOrange, lines: 0, hidden: true)
    private var configWatch: ConfigWatch.Token?, rows: [(entry: SettingsSchema.Entry, control: NSControl)] = [], shownModels: [ModelStorage.Model] = []

    override init() {
        panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 760), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        panel.title = localised("amanu settings", "Настройки amanu")
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.minSize = NSSize(width: 640, height: 460)
        panel.autorecalculatesKeyViewLoop = true

        let tabs = NSTabView()
        tabs.translatesAutoresizingMaskIntoConstraints = false
        tabs.addTabViewItem(tab("Setup", localised("Setup", "Настройка"), holding: setupTab()))
        tabs.addTabViewItem(tab("Advanced", localised("Advanced", "Дополнительно"), holding: SetupLayout.scroller(around: advancedForm())))

        let pathLine = SetupLayout.stack([
            Self.smallLabel(Config.path.path, color: .tertiaryLabelColor, truncate: .byTruncatingMiddle),
            SetupLayout.actionButton(localised("Reveal config", "Показать файл"), target: self, action: #selector(revealConfigClicked)),
        ], .horizontal, alignment: .centerY, spacing: 10)
        let footer = SetupLayout.stack([configProblems, restartNotice, strayKeys, pathLine], spacing: 6)
        footer.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        [tabs, footer].forEach(content.addSubview)
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: content.topAnchor, constant: 12), tabs.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            tabs.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12), footer.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 12),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20), footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
        panel.contentView = content
        configWatch = ConfigWatch.observe { [weak self] in self?.refresh() }
        setup.onStateChange = { [weak self] in self?.outstanding.stringValue = self?.setup.outstandingSentence ?? "" }
        setup.showsConfigProblems = false
        outstanding.stringValue = setup.outstandingSentence
        panel.setFrameAutosaveName("amanu.settings")
        if panel.frame.origin == .zero { panel.center() }
        refresh()
    }

    func windowWillClose(_ notification: Notification) { setup.stop() }
    func hide() { panel.orderOut(nil) }
    var isVisible: Bool { panel.isVisible }
    var renderedControls: [NSControl] { rows.map(\.control) }
    var outstandingLine: String { outstanding.stringValue }
    func show() {
        if !panel.isVisible { Analytics.track(.settingsOpened) }
        setup.reload()
        refresh()
        panel.makeKeyAndOrderFront(nil)
    }
    var modelLines: [String] {
        var found = [modelsTotal.stringValue], pending = modelsBox.subviews
        while let next = pending.popLast() {
            pending.append(contentsOf: next.subviews)
            if let field = next as? NSTextField { found.append(field.stringValue) }
            else if let button = next as? NSButton { found.append(button.title) }
        }
        return found
    }

    private static func smallLabel(_ text: String = "", color: NSColor = .secondaryLabelColor, truncate: NSLineBreakMode = .byWordWrapping, lines: Int = 1, width: CGFloat? = nil, hidden: Bool = false) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 11)
        label.textColor = color
        label.lineBreakMode = truncate
        label.maximumNumberOfLines = lines
        if let width { label.preferredMaxLayoutWidth = width }
        label.isHidden = hidden
        return label
    }

    private func setupTab() -> NSView {
        let scroll = SetupLayout.scroller(around: setup.view), divider = SetupLayout.hairline(), host = NSView()
        outstanding.font = .systemFont(ofSize: 12)
        outstanding.textColor = .secondaryLabelColor
        outstanding.lineBreakMode = .byTruncatingTail
        [divider, outstanding, host].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        [scroll, divider, outstanding].forEach(host.addSubview)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: host.topAnchor), scroll.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: host.trailingAnchor), divider.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: host.leadingAnchor), divider.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            outstanding.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 12),
            outstanding.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: SetupLayout.gutter),
            outstanding.trailingAnchor.constraint(lessThanOrEqualTo: host.trailingAnchor, constant: -SetupLayout.gutter),
            outstanding.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -12),
        ])
        return host
    }

    private func tab(_ identifier: String, _ label: String, holding view: NSView) -> NSTabViewItem {
        let item = NSTabViewItem(identifier: identifier), host = NSView()
        item.label = label
        SetupLayout.pin(view, to: host)
        item.view = host
        return item
    }

    private func advancedForm() -> NSView {
        let form = FlippedStackView()
        form.orientation = .vertical
        form.alignment = .leading
        form.spacing = 12
        form.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        for (index, section) in SettingsSchema.advancedSections.enumerated() {
            if index > 0 { form.setCustomSpacing(24, after: form.arrangedSubviews.last!) }
            form.addArrangedSubview(sectionHeader(section.title))
            section.entries.forEach { form.addArrangedSubview(makeRow(for: $0)) }
        }
        if Platform.supportsAnyLocalEngine {
            form.setCustomSpacing(24, after: form.arrangedSubviews.last!)
            [sectionHeader(localised("Models on disk", "Модели на диске")), modelsTotal, modelsBox].forEach(form.addArrangedSubview)
        }
        return form
    }

    private func refreshModels() {
        guard Platform.supportsAnyLocalEngine else { return }
        for view in modelsBox.arrangedSubviews {
            modelsBox.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        shownModels = modelStorage.all()
        let total = modelStorage.total(shownModels)
        modelsTotal.stringValue = total == 0
            ? localised("Nothing downloaded yet. The setup tab is where they are fetched.", "Пока ничего не скачано. Скачиваются они на вкладке настройки.")
            : localised("\(ModelStorage.describe(bytes: total)) in total · ", "всего \(ModelStorage.describe(bytes: total)) · ") + Home.current.abbreviating(shownModels[0].directory.deletingLastPathComponent().path)
        for (index, model) in shownModels.enumerated() { modelsBox.addArrangedSubview(modelRow(model, tag: index)) }
    }

    private func modelRow(_ model: ModelStorage.Model, tag: Int) -> NSView {
        let name = NSTextField(labelWithString: model.name)
        name.lineBreakMode = .byTruncatingTail
        let size = NSTextField(labelWithString: model.isDownloaded ? ModelStorage.describe(bytes: model.bytes) : localised("not downloaded · about ", "не скачана · около ") + ModelStorage.describe(bytes: model.advertisedBytes))
        size.textColor = model.isDownloaded ? .labelColor : .secondaryLabelColor
        size.alignment = .right
        let delete = SetupLayout.actionButton(localised("Delete", "Удалить"), target: self, action: #selector(deleteModelClicked(_:)))
        delete.tag = tag
        delete.isEnabled = model.isDownloaded
        let line = SetupLayout.stack([name, size, delete], .horizontal, alignment: .firstBaseline, spacing: 10)
        NSLayoutConstraint.activate([name.widthAnchor.constraint(equalToConstant: 190), size.widthAnchor.constraint(equalToConstant: 190)])
        return SetupLayout.stack([line, Self.smallLabel(Self.purpose(of: model.kind), lines: 0, width: 460)], spacing: 2)
    }

    private static func purpose(of kind: ModelStorage.Model.Kind) -> String {
        switch kind {
        case .parakeet: localised("Transcribes on this Mac, after the meeting.", "Расшифровывает на этом маке, после встречи.")
        case .whisper: localised("Local multilingual transcription with whisper.cpp.", "Локальная многоязычная расшифровка через whisper.cpp.")
        case .gigaAM: localised("Local Russian transcription with transcribe.cpp.", "Локальная русская расшифровка через transcribe.cpp.")
        case .live: localised("The live transcript shown during a meeting.", "Расшифровка, которая идёт прямо во время встречи.")
        }
    }
    private static func warningAlert(_ title: String, _ message: String, buttons: [String] = [], destructive: Bool = false) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        buttons.forEach { alert.addButton(withTitle: $0) }
        if destructive { alert.buttons.first?.hasDestructiveAction = true }
        return alert
    }

    @objc private func deleteModelClicked(_ sender: NSButton) {
        guard sender.tag < shownModels.count else { return }
        let model = shownModels[sender.tag]
        let choice = TranscriptionChoice.read(engine: Config.transcriptionEngine(), cloudProvider: Config.transcriptionCloudProvider(), enabled: Config.transcriptionEnabled(), localModels: Platform.supportsAnyLocalEngine, localEngine: Config.transcriptionLocalEngine(), appleSilicon: Platform.supportsAppleSiliconModels)
        let updates = ModelStorage.updatesAfterDeleting(model.kind, choice: choice, liveEnabled: Config.liveTranscriptionEnabled())
        guard Self.warningAlert(localised("Delete \(model.name)?", "Удалить \(model.name)?"), Self.consequence(of: model, choice: choice, switchesOff: !updates.isEmpty), buttons: [localised("Delete", "Удалить"), localised("Cancel", "Отмена")], destructive: true).runModal() == .alertFirstButtonReturn else { return }
        do { try modelStorage.delete(model) } catch {
            Self.warningAlert(localised("Couldn't delete \(model.name)", "Не удалось удалить \(model.name)"), error.localizedDescription).runModal()
            refreshModels()
            return
        }
        updates.forEach { Config.update(path: $0.path, value: $0.value) }
        if updates.isEmpty { refreshModels() }
        setup.refresh()
    }

    private static func consequence(of model: ModelStorage.Model, choice: TranscriptionChoice, switchesOff: Bool) -> String {
        let freed = localised("\(ModelStorage.describe(bytes: model.bytes)) comes back. ", "Освободится \(ModelStorage.describe(bytes: model.bytes)). ")
        guard switchesOff else { return freed + localised("It downloads again if you switch it back on.", "Скачается снова, если её опять включить.") }
        let detail = switch model.kind {
        case .live: localised("The live transcript goes off with it — otherwise the model comes back at the next meeting.", "Расшифровка по ходу встречи выключится — иначе модель вернётся на ближайшей встрече.")
        case .parakeet, .whisper, .gigaAM:
            choice.cloud
                ? localised("Transcribing on this Mac goes off with it, so meetings go to \(TranscriptionChoice.displayName(choice.provider)) instead.", "Расшифровка на этом маке выключится, и встречи пойдут в \(TranscriptionChoice.displayName(choice.provider)).")
                : localised("Nothing else is set up to transcribe, so transcription goes off entirely — otherwise the model comes back at the next meeting.", "Расшифровывать больше нечем, поэтому расшифровка выключится совсем — иначе модель вернётся на ближайшей встрече.")
        }
        return freed + detail
    }

    private func sectionHeader(_ title: String) -> NSView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        return label
    }

    private func makeRow(for entry: SettingsSchema.Entry) -> NSView {
        let control = makeControl(for: entry), label = NSTextField(labelWithString: entry.label)
        control.setAccessibilityLabel(entry.label)
        control.identifier = .init(entry.path.joined(separator: "."))
        control.tag = rows.count
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = 2
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let line = SetupLayout.stack([label, control], .horizontal, alignment: entry.kind.isMultiline ? .top : .firstBaseline, spacing: 10)
        let controlWidth: CGFloat = switch entry.kind {
        case .toggle: 40
        case .number: 110
        default: 260
        }
        NSLayoutConstraint.activate([label.widthAnchor.constraint(equalToConstant: 260), control.widthAnchor.constraint(equalToConstant: controlWidth)])
        rows.append((entry, control))
        let help = entry.help + (entry.needsRestart ? localised(" Takes effect at the next launch.", " Подействует при следующем запуске.") : "")
        return SetupLayout.stack([line, Self.smallLabel(help, lines: 0, width: 460)], spacing: 2)
    }

    private func makeControl(for entry: SettingsSchema.Entry) -> NSControl {
        let control: NSControl
        switch entry.kind {
        case .toggle: control = NSSwitch()
        case .choice(let options):
            let popup = NSPopUpButton()
            popup.addItems(withTitles: options)
            control = popup
        case .number, .text, .list:
            let field = NSTextField()
            field.placeholderString = SettingsSchema.describeDefault(entry)
            field.delegate = self
            control = field
        case .multilineText:
            let field = NSTextField()
            field.usesSingleLineMode = false
            field.lineBreakMode = .byWordWrapping
            field.maximumNumberOfLines = 0
            field.cell?.wraps = true
            field.cell?.isScrollable = false
            field.delegate = self
            field.heightAnchor.constraint(greaterThanOrEqualToConstant: 320).isActive = true
            control = field
        }
        control.target = self
        control.action = #selector(controlChanged(_:))
        return control
    }

    private func refresh() {
        let config = Config.raw()
        for row in rows {
            let stored = value(at: row.entry.path, in: config)
            switch row.entry.kind {
            case .toggle: (row.control as? NSSwitch)?.state = (stored as? Bool ?? row.entry.defaultValue as? Bool ?? false) ? .on : .off
            case .choice: if let selected = stored as? String ?? row.entry.defaultValue as? String { (row.control as? NSPopUpButton)?.selectItem(withTitle: selected) }
            case .list: row.control.stringValue = (stored as? [String] ?? []).joined(separator: ", ")
            case .number, .text: row.control.stringValue = stored.map { "\($0)" } ?? ""
            case .multilineText: row.control.stringValue = stored as? String ?? row.entry.defaultValue as? String ?? ""
            }
        }
        let stray = SettingsSchema.strayKeys(in: config)
        strayKeys.stringValue = stray.isEmpty ? "" : localised("Not read by this version: ", "Эта версия не читает: ") + stray.joined(separator: ", ")
        strayKeys.isHidden = stray.isEmpty
        let problems = Config.problems()
        configProblems.stringValue = problems.map(\.explanation).joined(separator: "\n")
        configProblems.isHidden = problems.isEmpty
        refreshModels()
    }

    private func value(at path: [String], in config: [String: Any]) -> Any? { path.reduce(config as Any?) { ($0 as? [String: Any])?[$1] } }
    @objc private func controlChanged(_ sender: NSControl) { commit(rows[sender.tag]) }
    func controlTextDidEndEditing(_ notification: Notification) { if let field = notification.object as? NSControl { commit(rows[field.tag]) } }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard rows.indices.contains(control.tag), rows[control.tag].entry.kind.isMultiline, commandSelector == #selector(NSResponder.insertNewline(_:)) else { return false }
        textView.insertNewlineIgnoringFieldEditor(nil)
        return true
    }

    private func commit(_ row: (entry: SettingsSchema.Entry, control: NSControl)) {
        let entry = row.entry
        let input: SettingsSchema.Input = switch entry.kind {
        case .toggle: .flag((row.control as? NSSwitch)?.state == .on)
        case .choice: .choice((row.control as? NSPopUpButton)?.titleOfSelectedItem ?? "")
        case .number, .text, .multilineText, .list: .text(row.control.stringValue)
        }
        let resolution = SettingsSchema.resolve(input, for: entry)
        let newValue: Any?
        switch resolution {
        case .set(let value): newValue = value
        case .clear: newValue = nil
        case .invalid:
            refresh()
            return
        }
        guard SettingsSchema.changes(resolution, from: value(at: entry.path, in: Config.raw())) else { return }
        Config.update(path: entry.path, value: newValue)
        if entry.needsRestart {
            restartNotice.stringValue = localised("“\(entry.label)” applies the next time amanu starts.", "«\(entry.label)» подействует при следующем запуске amanu.")
            restartNotice.isHidden = false
        }
        refresh()
    }

    @objc private func revealConfigClicked() {
        if FileManager.default.fileExists(atPath: Config.path.path) { NSWorkspace.shared.activateFileViewerSelecting([Config.path]) }
        else { NSWorkspace.shared.open(Config.path.deletingLastPathComponent()) }
    }
}
