import AppKit
import EventKit
import FluidAudio
import Foundation

@MainActor
final class SetupForm: NSObject, NSTextFieldDelegate {
    var isRecording: (() -> Bool)?
    var onStateChange: (() -> Void)?, onCalendarGranted: (() -> Void)?
    var storedTranscription: @MainActor () -> TranscriptionChoice = {
        TranscriptionChoice.read(engine: Config.transcriptionEngine(), cloudProvider: Config.transcriptionCloudProvider(), enabled: Config.transcriptionEnabled(), localModels: Platform.supportsAnyLocalEngine, localEngine: Config.transcriptionLocalEngine(), appleSilicon: Platform.supportsAppleSiliconModels)
    }
    var write: @MainActor ([String], Any?) -> Void = { Config.update(path: $0, value: $1) }
    var parakeetIsHere: @MainActor () -> Bool = {
        let v = ParakeetEngine.configuredVersion()
        return AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: v), version: v)
    }
    var fetchParakeet: @MainActor () async throws -> Void = { _ = try await AsrModels.downloadAndLoad(version: ParakeetEngine.configuredVersion()) }
    var checkKey: @MainActor (Credentials.Check) async -> Credentials.Verdict = { await $0.ask() }
    var playTestTone: @MainActor () async -> SetupPermissions.SystemAudioResult = { await SetupPermissions.testSystemAudio() }

    let view = FlippedStackView()
    var showsConfigProblems = true { didSet { refresh() } }

    private static let parakeetMegabytes = 460
    private var configWatch: ConfigWatch.Token?, activation: ConfigWatch.Token?
    private let launchRow = AccessRow(title: localised("Start at login", "Запуск при входе"), detail: localised("So a meeting is never missed because nobody opened amanu.", "Чтобы встреча не пропала из-за того, что amanu никто не открыл."), action: localised("Install", "Включить"), grantedNote: localised("installed", "включено"))
    private let micRow = AccessRow(title: localised("Microphone", "Микрофон"), detail: localised("Your side of the call.", "Ваша сторона разговора."), action: localised("Allow", "Разрешить"), grantedNote: localised("allowed", "разрешено"))
    private let audioRow = AccessRow(title: localised("System audio", "Звук системы"), detail: "", action: localised("Allow and test", "Разрешить и проверить"), grantedNote: localised("heard the tone", "тон услышан"))
    private let calendarRow = AccessRow(title: localised("Calendar", "Календарь"), detail: localised("Names the folder and the speakers from the invitees.", "По участникам события называет папку и говорящих."), action: localised("Allow", "Разрешить"), grantedNote: localised("allowed", "разрешено"), optional: true)
    private lazy var calendarStore = EKEventStore()
    private lazy var summaryKeyLink = link(localised("Get a key", "Получить ключ"), "https://console.anthropic.com/settings/keys")
    private lazy var systemAudio: SetupPermissions.SystemAudioResult? = SetupPermissions.rememberedSystemAudio(heardAt: SetupState.systemAudioHeardAt())

    private let cloudSwitch = NSSwitch(), localSwitch = NSSwitch(), keepAudio = NSSwitch(), liveTranscription = NSSwitch(), summariesOn = NSSwitch(), menuBarIcon = NSSwitch(), dockIcon = NSSwitch(), autoRecord = NSSwitch(), analytics = NSSwitch()
    private let cloudStatus = SetupLayout.status(), liveStatus = SetupLayout.status(), parakeetStatus = SetupLayout.status()
    private let providerCards = ChoiceGroup(), localEngineCards = ChoiceGroup(), summaryCards = ChoiceGroup()
    private let cloudKey = NSSecureTextField(), summaryKey = NSSecureTextField(), languageMode = NSPopUpButton(), language = NSPopUpButton()
    private let customLanguage = NSTextField(), summaryOpenAIBaseURL = NSTextField(), summaryOpenAIModel = NSTextField(), summaryOllamaBaseURL = NSTextField(), summaryOllamaModel = NSTextField()
    private let keyLine = SetupLayout.stack([], .horizontal, alignment: .centerY, spacing: 10), summaryOpenAIOptions = SetupLayout.stack([], spacing: 6), calendarPicker = NSPopover(), parakeetBar = NSProgressIndicator()
    private let liveModelStore = LiveTranscriptionModelStore(), modelStorage = ModelStorage(), whisperModelStore = WhisperModelStore(), gigaAMModelStore = GigaAMModelStore()
    private let recordingsPath = NSTextField(labelWithString: ""), folderDetail = SetupLayout.detail("", lines: 2)
    private let keyProvider = NSSegmentedControl(labels: ["OpenAI", "Anthropic", "OpenAI-compatible"], trackingMode: .selectOne, target: nil, action: nil)
    private let cloudKeyStatus = SetupForm.statusField(id: "transcription.key.status", lines: 2), summaryKeyStatus = SetupForm.statusField(id: "summary.key.status", lines: 2)
    private let languageNote = SetupForm.statusField(id: "transcription.language.note", lines: 0, width: 520), noIconsNote = SetupForm.statusField(lines: 3, width: 520)
    private let configProblems = SetupForm.statusField(lines: 0, width: 520, color: .systemOrange, hidden: true)
    private var pendingProvider: String?, replacingProvider: String?, provider = "assemblyai", parakeetProgress: Timer?, summaryOpenAIBaseURLRow: NSView?
    private var localDownloadButtons: [String: NSButton] = [:], localDownloadErrors: [String: String] = [:], summaryToolRuns: [String: Bool] = [:]
    private var verifiedDownloads: [String: Task<Void, Never>] = [:], liveDownloadTask: Task<Void, Never>?, parakeetDownload: Task<Void, Never>?, detectToolsTask: Task<Void, Never>?
    private var customLanguageSelected = false, liveDownloading = false, calendarGrant = false, toneRefused = false

    override init() {
        super.init()
        calendarPicker.behavior = .transient
        view.orientation = .vertical
        view.alignment = .leading
        view.spacing = SetupLayout.sectionGap
        view.edgeInsets = NSEdgeInsets(top: 22, left: SetupLayout.gutter, bottom: 22, right: SetupLayout.gutter)
        for (row, id, act) in [
            (launchRow, "access.login", { [weak self] in self?.startAtLogin() }),
            (micRow, "access.microphone", { [weak self] in Task { await self?.askMicrophone() } }),
            (audioRow, "access.system-audio", { [weak self] in Task { await self?.testSystemAudio() } }),
            (calendarRow, "access.calendar", { [weak self] in self?.calendarAction() }),
        ] as [(AccessRow, String, () -> Void)] {
            row.identifier = .init(id)
            row.onAct = act
        }
        let transcription: [NSView] = [transcriptionRows(), languageRow()] + (Platform.supportsLocalModels ? [SetupLayout.box([toggleRow(liveTranscription, action: #selector(liveTranscriptionToggled), title: localised("I want a live transcript during meetings", "Показывать расшифровку прямо во время встречи"), detail: localised("A 600 MB NVIDIA model downloads once. Nothing leaves this Mac, and the final transcript is still parakeet's.", "Один раз скачается модель NVIDIA, 600 МБ. С мака ничего не уходит, итоговую расшифровку всё равно делает parakeet."), trailing: [liveStatus])])] : [])
        wire(keepAudio, #selector(keepAudioChanged))
        ([
            configProblems,
            SetupLayout.section(localised("Access", "Доступ"), content: SetupLayout.box([launchRow, micRow, audioRow, calendarRow])),
            SetupLayout.section(localised("Transcription", "Расшифровка"), content: SetupLayout.group(transcription)),
            SetupLayout.section(localised("Files", "Файлы"), content: SetupLayout.box([folderRow(), SetupLayout.row(symbol: "waveform", title: SetupLayout.title(localised("Keep the audio after transcribing", "Оставлять звук после расшифровки")), trailing: [keepAudio])])),
            SetupLayout.section(localised("Summaries", "Саммари"), leading: summariesOn, content: summaryChoices()),
            SetupLayout.section(localised("Where amanu shows up", "Где видно amanu"), content: SetupLayout.group([SetupLayout.box([
                toggleRow(menuBarIcon, action: #selector(iconsChanged), title: localised("In the menu bar", "В строке меню"), detail: localised("The feather, with the clock beside it while a meeting records — and the menu with everything in it.", "Перо, во время встречи рядом с ним часы, и меню со всем остальным.")),
                toggleRow(dockIcon, action: #selector(iconsChanged), title: localised("In the Dock", "В доке"), detail: localised("And in ⌘-Tab. The Dock cannot run out of room the way the menu bar can, and clicking the icon shows the window.", "И в ⌘-Tab. В доке, в отличие от строки меню, место не кончается, а по щелчку значка открывается окно.")),
            ]), noIconsNote], spacing: SetupLayout.headerGap)),
            SetupLayout.box([toggleRow(autoRecord, action: #selector(autoRecordToggled), title: localised("Start recording automatically when a call app takes the mic", "Начинать запись, когда приложение звонка берёт микрофон"), detail: localised("And stop when it lets go. A call shorter than 45 seconds is thrown away.", "И заканчивать, когда отпустит. Звонок короче 45 секунд выбрасывается."))]),
            SetupLayout.box([toggleRow(analytics, action: #selector(analyticsToggled), title: localised("Send usage statistics", "Отправлять статистику об использовании"), detail: localised("Feature usage with a random installation identifier; no meeting content.", "Использование функций со случайным идентификатором установки; без содержимого встреч."), trailing: [link(localised("What exactly", "Что именно"), "https://github.com/gsamat/amanu/blob/master/docs/analytics.md")])]),
        ] as [NSView]).forEach {
            view.addArrangedSubview($0)
            $0.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -2 * SetupLayout.gutter).isActive = true
        }
        for (toggle, name) in [(cloudSwitch, "transcription.cloud"), (localSwitch, "transcription.local"), (liveTranscription, "transcription.live"), (keepAudio, "files.keep-audio"), (summariesOn, "summary.enabled"), (menuBarIcon, "icons.menu-bar"), (dockIcon, "icons.dock"), (autoRecord, "auto-record"), (analytics, "analytics")] {
            toggle.identifier = .init(name)
        }
        refresh()
        configWatch = ConfigWatch.observe { [weak self] in self?.refresh() }
        activation = ConfigWatch.Token(NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.cameBack() } })
    }

    func cameBack() { if view.window?.isVisible == true { refresh() } }
    func reload() {
        if parakeetDownload != nil, parakeetProgress == nil { watchParakeetSize() }
        refresh()
        restartToolDetection()
    }
    func stop() {
        calendarPicker.performClose(nil)
        detectToolsTask?.cancel()
        detectToolsTask = nil
        parakeetProgress?.invalidate()
        parakeetProgress = nil
        verifiedDownloads.values.forEach { $0.cancel() }
        verifiedDownloads.removeAll()
    }
    private func restartToolDetection() {
        detectToolsTask?.cancel()
        detectToolsTask = Task { [weak self] in await self?.detectTools() }
    }

    private func wire(_ control: NSControl, _ action: Selector, id: String? = nil, label: String? = nil) {
        control.target = self
        control.action = action
        if let id { control.identifier = .init(id) }
        if let label { control.setAccessibilityLabel(label) }
    }
    private func configureField(_ field: NSTextField, id: String, placeholder: String? = nil, font: NSFont? = SetupLayout.detailFont, width: CGFloat? = nil) {
        field.identifier = .init(id)
        field.delegate = self
        if let placeholder { field.placeholderString = placeholder }
        if let font { field.font = font }
        if let width { field.widthAnchor.constraint(equalToConstant: width).isActive = true }
    }
    private static func indentedStack(_ views: [NSView], top: CGFloat, spacing: CGFloat) -> NSStackView {
        let stack = SetupLayout.stack(views, spacing: spacing)
        stack.edgeInsets = NSEdgeInsets(top: top, left: 58, bottom: 13, right: 14)
        stack.arrangedSubviews.forEach { $0.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -72).isActive = true }
        return stack
    }
    private func toggleRow(_ toggle: NSSwitch, action: Selector, title: String, detail: String, width: CGFloat = 520, trailing: [NSView] = []) -> NSView {
        wire(toggle, action)
        return SetupLayout.row(leading: toggle, title: SetupLayout.title(title), detail: SetupLayout.detail(detail, lines: 2, width: width), trailing: trailing)
    }
    private static func statusField(id: String? = nil, lines: Int = 2, width: CGFloat? = nil, color: NSColor? = nil, hidden: Bool = false) -> NSTextField {
        let field = SetupLayout.status()
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = lines
        if let width { field.preferredMaxLayoutWidth = width }
        if let color { field.textColor = color }
        if let id { field.identifier = .init(id) }
        field.isHidden = hidden
        return field
    }
    private static func trackDownload(_ event: Analytics.Event, asset: String, reason: String? = nil) {
        Analytics.track(event, reason.map { [.asset: .text(asset), .reason: .text($0)] } ?? [.asset: .text(asset)])
    }
    private static func downloadFailed(_ error: Any) -> String { localised("download failed: ", "не удалось скачать: ") + "\(error)" }
    private func showProgressBar(max: Double) {
        parakeetBar.minValue = 0
        parakeetBar.maxValue = max
        parakeetBar.doubleValue = 0
        parakeetBar.isIndeterminate = false
        parakeetBar.isHidden = false
        parakeetStatus.isHidden = false
    }
    private func hideProgressBar(clearStatus: Bool = false) {
        parakeetBar.stopAnimation(nil)
        parakeetBar.isIndeterminate = false
        parakeetBar.isHidden = true
        if clearStatus {
            parakeetStatus.isHidden = true
            parakeetStatus.stringValue = ""
        }
    }

    private func transcriptionRows() -> NSView {
        let cloudRow = toggleRow(cloudSwitch, action: #selector(cloudToggled), title: localised("In the cloud", "В облаке"), detail: localised("Audio is uploaded to the provider's servers. Better on Russian, and tells apart multiple speakers.", "Звук уходит на серверы провайдера. Лучше слышит русский и различает нескольких говорящих."), width: 440, trailing: [cloudStatus])
        localEngineCards.adopt([
            ("parakeet", "Parakeet v3", localised("Fastest · about \(Self.parakeetMegabytes) MB", "Самая быстрая · около \(Self.parakeetMegabytes) МБ")),
            ("whisper", "Whisper large-v3-turbo", localised("Best multilingual accuracy · about 550 MB", "Лучшая точность на разных языках · около 550 МБ")),
            ("gigaam", "GigaAM v3", localised("Alternative for Russian · about 260 MB", "Альтернатива для русского · около 260 МБ")),
        ].map { id, title, detail in
            let download = SetupLayout.actionButton(localised("Download…", "Скачать…"), target: self, action: #selector(downloadLocalClicked(_:)))
            download.identifier = .init("transcription.download.\(id)")
            localDownloadButtons[id] = download
            return ChoiceCard(id: id, title: title, detail: detail, accessories: [download])
        })
        localEngineCards.onChange = { [weak self] in self?.localEnginePicked($0) }
        parakeetBar.style = .bar
        parakeetBar.controlSize = .small
        parakeetBar.maxValue = Double(Self.parakeetMegabytes)
        parakeetBar.widthAnchor.constraint(equalToConstant: 90).isActive = true
        hideProgressBar(clearStatus: true)
        let localRow = toggleRow(localSwitch, action: #selector(localToggled), title: localised("On this Mac", "На этом маке"), detail: localised("Nothing leaves the machine; local transcripts label speakers as me / them.", "С мака ничего не уходит; локальные расшифровки помечают спикеров как «я»/«они»."), width: 440)
        let progress = SetupLayout.stack([parakeetBar, parakeetStatus, NSView()], .horizontal, alignment: .centerY, spacing: 8)
        let localBlock = SetupLayout.stack([localRow, Self.indentedStack([SetupLayout.cards(localEngineCards.cards), progress], top: 0, spacing: 9)])
        localBlock.arrangedSubviews.forEach { $0.widthAnchor.constraint(equalTo: localBlock.widthAnchor).isActive = true }
        return SetupLayout.box([cloudRow, providerRow(), localBlock])
    }
    private func providerRow() -> NSView {
        providerCards.adopt([
            ("assemblyai", "AssemblyAI", localised("$0.23 an hour. No limit on meeting length.", "$0,23 за час. Без ограничения на длину встречи."), "https://www.assemblyai.com/dashboard/signup"),
            ("openai", "OpenAI", localised("$0.36 an hour. Same key as summaries.", "$0,36 за час. Тот же ключ, что и для саммари."), "https://platform.openai.com/api-keys"),
            ("elevenlabs", "ElevenLabs", localised("Scribe v2. $0.44 an hour for a two-channel call.", "Scribe v2. $0,44 за час разговора с двумя каналами."), "https://elevenlabs.io/app/developers/api-keys"),
        ].map { id, title, detail, url in
            ChoiceCard(id: id, title: title, detail: detail, accessories: [link(localised("Get a key", "Получить ключ"), url), SetupLayout.inlineLink(localised("Change key", "Сменить ключ"), id: "change-key.\(id)", target: self, action: #selector(changeKeyClicked(_:)))])
        })
        providerCards.onChange = { [weak self] in self?.providerPicked($0) }
        configureField(cloudKey, id: "transcription.key", placeholder: localised("paste key", "вставьте ключ"), width: 220)
        keyLine.setViews([cloudKey, cloudKeyStatus, NSView()], in: .leading)
        return Self.indentedStack([SetupLayout.cards(providerCards.cards), keyLine], top: 12, spacing: 10)
    }
    private func languageRow() -> NSView {
        let label = NSTextField(labelWithString: localised("Recognition language", "Язык распознавания"))
        label.font = .systemFont(ofSize: 13)
        label.textColor = .secondaryLabelColor
        wire(languageMode, #selector(languageModeChanged), id: "transcription.language_mode", label: localised("Language mode", "Режим языка"))
        wire(language, #selector(languageChanged), id: "transcription.language", label: label.stringValue)
        let menu = NSMenu()
        ([menuItem(localised("Choose a language…", "Выберите язык…")), .separator()]
            + MeetingLanguages.menu.enumerated().flatMap { ($0 == MeetingLanguages.pinned.count ? [.separator()] : []) + [menuItem($1.name, value: $1.code)] }
            + [.separator(), menuItem(localised("Other language…", "Другой язык…"), value: "other")]).forEach(menu.addItem)
        language.menu = menu
        configureField(customLanguage, id: "transcription.language.custom", placeholder: localised("Language code, e.g. ja", "Код языка, например ja"), font: nil, width: 150)
        customLanguage.setAccessibilityLabel(customLanguage.placeholderString)
        customLanguage.translatesAutoresizingMaskIntoConstraints = false
        return SetupLayout.stack([SetupLayout.stack([label, languageMode, language, NSView()], .horizontal, alignment: .centerY, spacing: 10), customLanguage, languageNote], spacing: 4)
    }
    private func menuItem(_ title: String, value: String? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.representedObject = value
        return item
    }
    private var selectedLanguage: String? {
        let code = language.selectedItem?.representedObject as? String
        return code == "other" ? customLanguage.stringValue : code
    }
    private static var folderAdvice: String { localised("Outside Documents and Desktop, so macOS never has to ask.", "Вне Документов и Рабочего стола — macOS не будет спрашивать.") }
    private func folderRow() -> NSView {
        recordingsPath.font = SetupLayout.monoFont
        recordingsPath.lineBreakMode = .byTruncatingMiddle
        folderDetail.stringValue = Self.folderAdvice
        return SetupLayout.row(symbol: "folder", title: recordingsPath, detail: folderDetail, trailing: [SetupLayout.actionButton(localised("Choose…", "Выбрать…"), target: self, action: #selector(chooseFolder))])
    }
    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = Config.resolveRoot(cliOverride: nil)
        panel.prompt = localised("Use folder", "Выбрать папку")
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        Config.update(path: ["recordings_dir"], value: Home.current.abbreviating(chosen.path))
        folderDetail.stringValue = isRecording?() == true ? localised("The recording in progress stays in the old folder; the next one goes here.", "Идущая запись останется в старой папке, следующая ляжет сюда.") : Self.folderAdvice
        refresh()
    }
    private func summaryChoices() -> NSView {
        let claude = ChoiceCard(id: "claude-cli", title: "Claude Code", detail: localised("On the subscription you're already signed into. No key.", "По подписке, в которую вы уже вошли. Ключ не нужен."), accessories: [link(localised("Install it", "Установить"), "https://claude.com/product/claude-code")])
        let codex = ChoiceCard(id: "codex-cli", title: "Codex", detail: localised("Same deal, on your OpenAI subscription.", "То же самое, но по подписке OpenAI."), accessories: [link(localised("Install it", "Установить"), "https://developers.openai.com/codex/cli/")])
        wire(summariesOn, #selector(summariesToggled))
        wire(keyProvider, #selector(keyProviderChanged))
        keyProvider.selectedSegment = 1
        configureField(summaryKey, id: "summary.key", placeholder: "sk-ant-…")
        let baseURLRow = summaryFieldRow(localised("Base URL", "URL сервера"), summaryOpenAIBaseURL, id: "summary.openai_base_url")
        summaryOpenAIBaseURLRow = baseURLRow
        [baseURLRow, summaryFieldRow(localised("Model", "Модель"), summaryOpenAIModel, id: "summary.openai_model")].forEach(summaryOpenAIOptions.addArrangedSubview)
        let key = ChoiceCard(id: "api-key", title: localised("My own key", "Свой ключ"), detail: localised("Billed per meeting, needs no CLI.", "Оплата за встречу, без CLI."), accessories: [keyProvider, summaryKey, summaryOpenAIOptions, summaryKeyStatus, summaryKeyLink])
        let ollamaOptions = SetupLayout.stack([summaryFieldRow(localised("Base URL", "URL сервера"), summaryOllamaBaseURL, id: "summary.ollama_base_url"), summaryFieldRow(localised("Model", "Модель"), summaryOllamaModel, id: "summary.ollama_model")], spacing: 6)
        let ollama = ChoiceCard(id: "ollama", title: "Ollama", detail: localised("Local by default. A remote URL sends the transcript there.", "По умолчанию локально. Удалённый URL получит расшифровку."), accessories: [ollamaOptions, link(localised("Install Ollama", "Установить Ollama"), "https://ollama.com/download/mac")])
        summaryCards.adopt([claude, codex, key, ollama])
        summaryCards.onChange = { [weak self] id in
            guard let self else { return }
            Config.update(path: ["summary", "backend"], value: SetupSelection.summaryBackend(choice: id, keyBackend: selectedKeyBackend))
            refresh()
        }
        return SetupLayout.group([SetupLayout.cards([claude, codex, key]), ollama, SetupLayout.detail(localised("Claude, Codex and API models receive meeting content. Ollama stays on this Mac only with a localhost URL.", "Claude, Codex и API-модели получают данные встречи. Ollama остаётся на этом маке только с localhost URL."), lines: 2, width: 520)], spacing: SetupLayout.cardGap)
    }

    private func link(_ title: String, _ url: String) -> NSButton { SetupLayout.link(title, url, target: self, action: #selector(linkClicked(_:))) }
    nonisolated static func noIconsNote(menuBar: Bool, dock: Bool) -> String {
        !menuBar && !dock ? localised("amanu keeps recording with no icon anywhere. To bring the window back, open Amanu again — from Spotlight, or from Applications.", "amanu продолжит записывать, но её нигде не будет видно. Чтобы вернуть окно, откройте Amanu ещё раз — из Spotlight или из папки «Программы».") : ""
    }
    private static var day: DateFormatter {
        let formatter = DateFormatter()
        var locale = Locale.Components(locale: .current)
        locale.languageComponents.languageCode = .init(InterfaceLanguage.current.rawValue)
        formatter.locale = Locale(components: locale)
        formatter.setLocalizedDateFormatFromTemplate("d MMM")
        return formatter
    }

    @objc private func linkClicked(_ sender: NSButton) { if let url = sender.identifier.flatMap({ URL(string: $0.rawValue) }) { NSWorkspace.shared.open(url) } }
    @objc private func iconsChanged() {
        Config.update(path: ["menu_bar_icon"], value: menuBarIcon.state == .on ? nil : false)
        Config.update(path: ["dock_icon"], value: dockIcon.state == .on ? nil : false)
    }
    @objc private func keepAudioChanged() { Config.update(path: ["keep_audio"], value: keepAudio.state == .on ? true : nil) }
    @objc private func autoRecordToggled() { Config.update(path: ["auto_record", "enabled"], value: autoRecord.state == .on ? nil : false) }
    @objc private func analyticsToggled() { Config.update(path: ["analytics"], value: analytics.state == .on ? nil : false) }
    @objc private func summariesToggled() {
        Config.update(path: ["summary", "enabled"], value: summariesOn.state == .on ? nil : false)
        refresh()
    }
    private func promptForKey(pending: String? = nil, replacing: String? = nil) {
        pendingProvider = pending
        replacingProvider = replacing
        refresh()
        view.window?.makeFirstResponder(cloudKey)
    }
    @objc private func cloudToggled() {
        if cloudSwitch.state == .on, !Credentials.hasTranscriptionKey(for: provider) {
            cloudSwitch.state = .off
            return promptForKey(pending: provider)
        }
        replacingProvider = nil
        pendingProvider = nil
        commitTranscription()
    }
    private func providerPicked(_ id: String) {
        guard Credentials.hasTranscriptionKey(for: id) else { return promptForKey(pending: id) }
        replacingProvider = nil
        pendingProvider = nil
        provider = id
        cloudSwitch.state = .on
        commitTranscription()
    }
    @objc private func localToggled() {
        commitTranscription()
        if localSwitch.state == .on { downloadLocalIfNeeded() }
    }
    private func localEnginePicked(_ id: String) {
        localEngineCards.select(id)
        commitTranscription()
        if localSwitch.state == .on { downloadLocalIfNeeded(id) }
    }
    private func strippedId(_ sender: NSButton, prefix: String) -> String? {
        guard let raw = sender.identifier?.rawValue, raw.hasPrefix(prefix) else { return nil }
        return String(raw.dropFirst(prefix.count))
    }
    @objc private func downloadLocalClicked(_ sender: NSButton) {
        guard let id = strippedId(sender, prefix: "transcription.download."), Config.localEngines.contains(id) else { return }
        localSwitch.state = .on
        localEnginePicked(id)
    }
    private func commitTranscription() {
        TranscriptionChoice(cloud: cloudSwitch.state == .on, local: localSwitch.state == .on && Platform.supportsAnyLocalEngine, provider: provider, localEngine: Platform.resolvedLocalEngine(localEngineCards.selected ?? transcriptionChoice.localEngine)).updates.forEach { write($0.path, $0.value) }
        refresh()
    }
    @objc private func changeKeyClicked(_ sender: NSButton) {
        guard let id = strippedId(sender, prefix: "change-key."), Config.cloudEngines.contains(id) else { return }
        promptForKey(replacing: id)
    }
    @objc private func liveTranscriptionToggled() {
        let enabled = liveTranscription.state == .on
        Config.update(path: ["live_transcription", "enabled"], value: enabled ? true : nil)
        if enabled { return downloadLiveModel() }
        liveDownloadTask?.cancel()
        liveDownloadTask = nil
        liveDownloading = false
        refresh()
    }

    private func downloadLiveModel() {
        guard !liveDownloading else { return }
        let prompt = LiveTranscriptionLanguage.prompt(for: Config.transcriptionLanguageHint())
        if liveModelStore.isReady(language: prompt) {
            liveStatus.stringValue = localised("downloaded", "скачана")
            return refresh()
        }
        Self.trackDownload(.modelDownloadStarted, asset: "nemotron-live")
        liveDownloading = true
        liveStatus.stringValue = localised("preparing download…", "готовлюсь скачивать…")
        refresh()
        liveDownloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await liveModelStore.download(language: prompt) { [weak self] f in
                    Task { @MainActor in self?.liveStatus.stringValue = localised("downloading — \(Int(f * 100))% of about 600 MB", "скачивание — \(Int(f * 100))% из примерно 600 МБ") }
                }
                let ready = liveModelStore.isReady(language: prompt)
                Self.trackDownload(ready ? .modelDownloadFinished : .modelDownloadFailed, asset: "nemotron-live", reason: ready ? nil : Analytics.Reason.noModel.rawValue)
                liveStatus.stringValue = ready ? localised("downloaded", "скачана") : localised("download incomplete — turn off and on to retry", "скачалось не всё — выключите и включите, чтобы повторить")
            } catch is CancellationError {
                liveStatus.stringValue = localised("download paused", "скачивание остановлено")
            } catch {
                Self.trackDownload(.modelDownloadFailed, asset: "nemotron-live", reason: Analytics.reason(for: error).rawValue)
                liveStatus.stringValue = Self.downloadFailed(error.localizedDescription)
            }
            liveDownloading = false
            liveDownloadTask = nil
            refresh()
        }
    }

    @objc private func keyProviderChanged() {
        summaryKeyStatus.stringValue = ""
        summaryKey.stringValue = ""
        let backend = selectedKeyBackend
        if backend == "openai-api" { Config.update(path: ["summary", "openai_compatible"], value: keyProvider.selectedSegment == 2) }
        if summaryCards.selected == "api-key" { Config.update(path: ["summary", "backend"], value: backend) }
        showKeyProvider()
    }
    private func showKeyProvider() {
        summaryKey.placeholderString = selectedKeyBackend == "anthropic-api" ? "sk-ant-…" : localised("API key", "API-ключ")
        summaryOpenAIOptions.isHidden = selectedKeyBackend != "openai-api"
        summaryOpenAIBaseURLRow?.isHidden = keyProvider.selectedSegment != 2
        summaryKeyLink.isHidden = keyProvider.selectedSegment == 2
        summaryKeyLink.identifier = .init(selectedKeyBackend == "anthropic-api" ? "https://console.anthropic.com/settings/keys" : "https://platform.openai.com/api-keys")
    }
    private var selectedKeyBackend: String { keyProvider.selectedSegment == 1 ? "anthropic-api" : "openai-api" }
    private func summaryFieldRow(_ title: String, _ field: NSTextField, id: String) -> NSView {
        configureField(field, id: id)
        field.lineBreakMode = .byTruncatingMiddle
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setAccessibilityLabel(title)
        let label = NSTextField(labelWithString: title)
        label.font = SetupLayout.detailFont
        label.textColor = .secondaryLabelColor
        label.widthAnchor.constraint(equalToConstant: 76).isActive = true
        return SetupLayout.stack([label, field], .horizontal, alignment: .firstBaseline, spacing: 8)
    }

    private func startAtLogin() {
        if isRecording?() == true { return launchRow.update(.denied, detail: localised("not while a recording is running — stop it and try again", "не сейчас: идёт запись — остановите её и попробуйте снова")) }
        do { if try LoginItem.register() == .needsApproval { LoginItem.openSettings() } }
        catch { launchRow.update(.denied, detail: localised("couldn't register at login: ", "не удалось включить: ") + error.localizedDescription) }
        refresh()
    }
    private func askMicrophone() async {
        if await SetupPermissions.requestMicrophone() == .denied { SetupPermissions.openSettings(.microphone) }
        refresh()
    }
    private func calendarAction() {
        guard calendarAccess == .granted else {
            Task { await askCalendar() }
            return
        }
        guard !calendarPicker.isShown else { return }
        calendarPicker.contentViewController = CalendarPicker(calendars: calendarStore.calendars(for: .event))
        calendarRow.show(calendarPicker)
    }
    private func askCalendar() async {
        let state = await SetupPermissions.requestCalendar(using: calendarStore)
        calendarGrant = state == .granted
        if calendarGrant { onCalendarGranted?() }
        if state == .denied { SetupPermissions.openSettings(.calendar) }
        refresh()
    }
    private var calendarAccess: SetupPermissions.State {
        let state = SetupPermissions.calendar()
        return state == .notAsked && calendarGrant ? .granted : state
    }
    private func testSystemAudio() async {
        if isRecording?() == true {
            toneRefused = true
            return refresh()
        }
        audioRow.working(localised("playing a tone…", "играет тон…"))
        let result = await playTestTone()
        systemAudio = result
        if result == .heard { SetupState.rememberSystemAudioHeard() } else { SetupPermissions.openSettings(.systemAudio) }
        refresh()
    }

    private func downloadLocalIfNeeded(_ requestedEngine: String? = nil) {
        let engine = requestedEngine ?? transcriptionChoice.localEngine
        localDownloadErrors[engine] = nil
        parakeetStatus.stringValue = ""
        switch engine {
        case "whisper": downloadVerified(id: "whisper", asset: "whisper-large-v3-turbo-q5_0", mb: 550, bytesOnDisk: whisperModelStore.bytesOnDisk) { [whisperModelStore] in try await whisperModelStore.download(progress: $0) }
        case "gigaam": downloadVerified(id: "gigaam", asset: "gigaam-v3-e2e-ctc-q8_0", mb: 260, bytesOnDisk: gigaAMModelStore.bytesOnDisk) { [gigaAMModelStore] in try await gigaAMModelStore.download(progress: $0) }
        default: downloadParakeetIfNeeded()
        }
    }
    private func downloadVerified(id: String, asset: String, mb: Int, bytesOnDisk: Int, run: @escaping @Sendable (@escaping VerifiedModelStore.ProgressHandler) async throws -> URL) {
        guard bytesOnDisk == 0, verifiedDownloads[id] == nil else { return }
        Self.trackDownload(.modelDownloadStarted, asset: asset)
        showProgressBar(max: 1)
        verifiedDownloads[id] = Task { [weak self] in
            var downloadError: Error?
            do {
                _ = try await run { [weak self] update in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.parakeetBar.isHidden = false
                        if let fraction = update.fraction {
                            self.parakeetBar.isIndeterminate = false
                            self.parakeetBar.doubleValue = fraction
                            self.parakeetStatus.stringValue = localised("downloading · \(Int(fraction * 100))% of about \(mb) MB", "скачивание · \(Int(fraction * 100))% из примерно \(mb) МБ")
                        } else {
                            self.parakeetBar.isIndeterminate = true
                            self.parakeetBar.startAnimation(nil)
                            self.parakeetStatus.stringValue = localised("downloading · about \(mb) MB", "скачивание · около \(mb) МБ")
                        }
                        self.localEngineCards.card(id)?.report(self.parakeetStatus.stringValue)
                    }
                }
                Self.trackDownload(.modelDownloadFinished, asset: asset)
            } catch is CancellationError {} catch {
                Self.trackDownload(.modelDownloadFailed, asset: asset, reason: Analytics.reason(for: error).rawValue)
                downloadError = error
            }
            guard let self else { return }
            if let downloadError { localDownloadErrors[id] = Self.downloadFailed(downloadError) }
            hideProgressBar()
            verifiedDownloads[id] = nil
            refresh()
        }
        refresh()
    }
    private func downloadParakeetIfNeeded() {
        guard !parakeetIsHere(), parakeetDownload == nil else { return }
        let asset = Config.transcriptionModel() == "v2" ? "parakeet-v2" : "parakeet-v3"
        Self.trackDownload(.modelDownloadStarted, asset: asset)
        watchParakeetSize()
        let fetch = fetchParakeet
        parakeetDownload = Task { [weak self] in
            var failure: String?
            do {
                try await fetch()
                Self.trackDownload(.modelDownloadFinished, asset: asset)
            } catch {
                Self.trackDownload(.modelDownloadFailed, asset: asset, reason: Analytics.reason(for: error).rawValue)
                failure = Self.downloadFailed(error)
            }
            guard let self else { return }
            if let failure { localDownloadErrors["parakeet"] = failure }
            parakeetDownload = nil
            parakeetProgress?.invalidate()
            parakeetProgress = nil
            hideProgressBar()
            refresh()
        }
        refresh()
    }
    private func watchParakeetSize() {
        parakeetProgress?.invalidate()
        let cache = AsrModels.defaultCacheDirectory(for: ParakeetEngine.configuredVersion())
        showProgressBar(max: Double(Self.parakeetMegabytes))
        parakeetProgress = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                let mb = Self.megabytes(of: cache), text = localised("\(mb) of about \(Self.parakeetMegabytes) MB", "\(mb) из примерно \(Self.parakeetMegabytes) МБ")
                self?.parakeetBar.doubleValue = Double(mb)
                self?.parakeetStatus.stringValue = text
                self?.localEngineCards.card("parakeet")?.report(text)
            }
        }
    }
    private static func megabytes(of dir: URL) -> Int {
        guard let walker = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total = 0
        for case let url as URL in walker { total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        return total / 1_048_576
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        if field === customLanguage {
            if customLanguage.isEnabled, !customLanguage.isHidden {
                Config.setTranscriptionLanguage(mode: "fixed", language: selectedLanguage)
                refresh()
            }
            return
        }
        if field === cloudKey { Task { await saveCloudKey() } }
        if field === summaryKey { Task { await saveSummaryKey() } }
        if let key = [(summaryOpenAIBaseURL, Config.Key.summaryOpenAIBaseURL), (summaryOpenAIModel, .summaryOpenAIModel), (summaryOllamaBaseURL, .summaryOllamaBaseURL), (summaryOllamaModel, .summaryOllamaModel)].first(where: { $0.0 === field })?.1 {
            let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let defaultValue = SettingsSchema.sections.flatMap(\.entries).first { $0.path == key.path }?.defaultValue as? String
            Config.update(path: key.path, value: (value.isEmpty || value == defaultValue) ? nil : value)
            refresh()
            if key == .summaryOllamaBaseURL || key == .summaryOllamaModel { restartToolDetection() }
        }
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        let fields: [NSControl] = [cloudKey, summaryKey, customLanguage, summaryOpenAIBaseURL, summaryOpenAIModel, summaryOllamaBaseURL, summaryOllamaModel]
        guard selector == #selector(NSResponder.insertNewline(_:)), fields.contains(where: { $0 === control }) else { return false }
        control.window?.makeFirstResponder(nil)
        return true
    }
    @objc private func languageChanged() {
        customLanguageSelected = language.selectedItem?.representedObject as? String == "other"
        Config.setTranscriptionLanguage(mode: "fixed", language: selectedLanguage)
        refresh()
    }
    @objc private func languageModeChanged() {
        guard let mode = languageMode.selectedItem?.representedObject as? String, mode != "legacy" else { return }
        Config.setTranscriptionLanguage(mode: mode, language: selectedLanguage)
        refresh()
    }

    private func refreshLanguage() {
        let policy = Config.transcriptionLanguagePolicy()
        let oldPin = Config.text(.legacyWhisperLanguage, in: Config.raw())?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasOldPin = Config.transcriptionLanguageMode() == nil && oldPin != nil && oldPin != "auto" && oldPin != ""
        let legacyChoice = policy.isLegacy || (hasOldPin && policy.fixedLanguage == nil)
        let menu = NSMenu()
        ((legacyChoice ? [(localised("Previous policy", "Прежний режим"), "legacy")] : []) + [(localised("Automatic", "Автоматически"), "auto"), (localised("Fixed", "Фиксированный"), "fixed")]).forEach { menu.addItem(menuItem($0.0, value: $0.1)) }
        languageMode.menu = menu
        let mode = Config.transcriptionLanguageMode() ?? (legacyChoice ? "legacy" : (policy.fixedLanguage == nil ? "auto" : "fixed"))
        languageMode.select(menu.items.first { $0.representedObject as? String == mode } ?? menu.items.first)
        let code = policy.fixedLanguage ?? Config.transcriptionLanguage()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let item = language.menu?.items.first { $0.representedObject as? String == code }
        if code != nil, item != nil { customLanguageSelected = false }
        let other = (code != nil && item == nil) || customLanguageSelected
        language.select(other ? language.menu?.items.last : (item ?? language.menu?.items.first))
        customLanguage.stringValue = other ? (code ?? "") : ""
        language.isEnabled = mode != "auto"
        language.isHidden = mode == "auto"
        customLanguage.isEnabled = language.isEnabled
        customLanguage.isHidden = !other || mode == "auto"
        let engine = Config.transcriptionEngine()
        let local = engine == "auto" ? Platform.resolvedLocalEngine(Config.transcriptionLocalEngine()) : (Config.localEngines.contains(engine) ? Platform.resolvedLocalEngine(engine) : engine)
        let unsupported = policy.unsupportedReason(engine: local, model: Config.transcriptionModel())
        var note = legacyChoice && !policy.isLegacy ? localised("Keeping the previous per-engine language behavior.", "Сохранено прежнее поведение выбора языка для движков.") : policy.explanation
        if hasOldPin { note += localised(" Legacy Whisper language: \(oldPin ?? ""). Choosing a common mode replaces this setting.", " Сохранён старый язык Whisper: \(oldPin ?? ""). Выбор общего режима заменит эту настройку.") }
        if let unsupported { note += engine == "auto" && Platform.supportsAnyLocalEngine ? localised(" Local fallback (\(local)): ", " Резервный локальный движок (\(local)): ") + unsupported : " " + unsupported }
        else if local == "gigaam" { note += engine == "auto" ? localised(" The local fallback recognises Russian only.", " Резервный локальный движок распознаёт только русский.") : localised(" This model recognises Russian only.", " Эта модель распознаёт только русский.") }
        else if local == "parakeet", Config.transcriptionModel() == "v2" { note += engine == "auto" ? localised(" The local fallback recognises English only.", " Резервный локальный движок распознаёт только английский.") : localised(" This model recognises English only.", " Эта модель распознаёт только английский.") }
        languageNote.stringValue = note
        languageNote.textColor = unsupported == nil ? .secondaryLabelColor : .systemOrange
    }

    private static var checkingKey: String { localised("checking…", "проверяю…") }
    private func verifyAndSaveKey(_ key: String, field: NSSecureTextField, status: NSTextField, slot: Credentials.Slot, service: Credentials.Check.Service, hasSaved: Bool) async -> Bool {
        status.stringValue = Self.checkingKey
        let verdict = await checkKey(Credentials.Check(service: service, key: key))
        guard verdict == .works else {
            status.stringValue = verdict.sentence(keepingSaved: hasSaved)
            return false
        }
        do { try Credentials.writeSecret(key, to: slot.path) } catch {
            status.stringValue = localised("couldn't save the key: ", "не удалось сохранить ключ: ") + "\(error)"
            return false
        }
        field.stringValue = ""
        status.stringValue = verdict.sentence(keepingSaved: true)
        return true
    }
    func saveCloudKey() async {
        let replacementOnly = TranscriptionChoice.keyReplacementOnly(replacing: replacingProvider, pending: pendingProvider), target = pendingProvider ?? replacingProvider ?? provider
        let key = cloudKey.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        let slot = Credentials.transcriptionSlot(for: target, in: Config.raw())
        guard slot.isAmanus else {
            cloudKeyStatus.stringValue = Credentials.notOursToWrite(slot)
            return
        }
        let service: Credentials.Check.Service = target == "openai" ? .openAI(baseURL: "https://api.openai.com/v1") : target == "elevenlabs" ? .elevenLabs : .assemblyAI
        guard await verifyAndSaveKey(key, field: cloudKey, status: cloudKeyStatus, slot: slot, service: service, hasSaved: Credentials.hasTranscriptionKey(for: target)) else { return }
        replacingProvider = nil
        if replacementOnly { return refresh() }
        provider = target
        pendingProvider = nil
        cloudSwitch.state = .on
        commitTranscription()
    }
    func saveSummaryKey() async {
        let key = summaryKey.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        let backend = selectedKeyBackend, config = Config.raw(), slot = Credentials.summarySlot(for: backend, in: config)
        guard slot.isAmanus else {
            summaryKeyStatus.stringValue = Credentials.notOursToWrite(slot)
            return
        }
        var service: Credentials.Check.Service = .anthropic
        if backend != "anthropic-api" {
            let baseURL = Config.summary(in: config).openAIBaseURL
            do { _ = try OpenAICompatible.url(baseURL: baseURL, path: "models") } catch {
                summaryKeyStatus.stringValue = "\(error)"
                return
            }
            service = .openAI(baseURL: baseURL)
        }
        guard await verifyAndSaveKey(key, field: summaryKey, status: summaryKeyStatus, slot: slot, service: service, hasSaved: Config.secret(at: slot.path) != nil) else { return }
        Config.update(path: ["summary", "backend"], value: backend)
        refresh()
    }

    func detectTools() async {
        Tooling.forget()
        let claude = await Task.detached { Tooling.probe("claude") }.value
        let codex = await Task.detached { Tooling.probe("codex") }.value
        let ollama = await Task.detached { Tooling.probe("ollama") }.value
        let models = await Tooling.ollamaModels(), summary = Config.summary()
        for (id, tool) in [("claude-cli", claude), ("codex-cli", codex)] {
            summaryCards.card(id)?.report(Self.describe(tool), good: tool?.version != nil)
            summaryCards.card(id)?.showLink(tool == nil)
        }
        let ollamaCard = summaryCards.card("ollama"), ollamaIsLocal = OllamaClient.isLocal(baseURL: summary.ollamaBaseURL)
        if let models {
            let names = models.prefix(2).map(\.name).joined(separator: ", "), selected = SetupSelection.ollamaModel(named: summary.ollamaModel, in: models)
            ollamaCard?.report(models.isEmpty ? localised("running, no models", "работает, моделей нет") : selected == nil ? localised("selected model missing · ", "нет выбранной модели · ") + names : localised("running · ", "работает · ") + names + (ollamaIsLocal && selected?.isRemote == false ? "" : localised(" · remote", " · удалённо")), good: selected != nil)
        } else {
            ollamaCard?.report(ollama == nil ? localised("not here", "не установлена") : localised("installed, not running", "установлена, но не запущена"))
        }
        ollamaCard?.showLink(ollama == nil && ollamaIsLocal)
        summaryToolRuns = ["claude-cli": claude?.runs == true, "codex-cli": codex?.runs == true, "ollama": models.map { SetupSelection.ollamaModel(named: summary.ollamaModel, in: $0) != nil } ?? false]
        refresh()
    }
    private static func describe(_ tool: Tooling.Found?) -> String {
        guard let tool else { return localised("not here", "не установлен") }
        return tool.version.map { localised("answers · ", "отвечает · ") + $0 } ?? localised("found but it doesn't run from here", "нашёлся, но отсюда не запускается")
    }
    private var transcriptionChoice: TranscriptionChoice { storedTranscription() }
    private var localModelIsDownloaded: Bool {
        let engine = transcriptionChoice.localEngine
        return !Platform.supportsLocalEngine(engine) || ((engine == "whisper" || engine == "gigaam") ? localModel(engine).isDownloaded : parakeetIsHere())
    }
    private var localModelIsWantedAndMissing: Bool { transcriptionChoice.needsLocalModel(downloaded: localModelIsDownloaded) }
    private var chosenSummaryIsMissing: Bool {
        let summary = Config.summary()
        guard summary.enabled else { return false }
        return switch SetupSelection.summaryChoice(backend: summary.backend) {
        case let looked where summaryToolRuns[looked] != nil: summaryToolRuns[looked] == false
        case "api-key": summary.backend == "openai-api" ? Credentials.summaryOpenAIKey() == nil : Config.anthropicKey() == nil
        default: false
        }
    }

    func refresh() {
        switch LoginItem.status() {
        case .enabled: launchRow.update(.granted, note: localised("on", "включено"))
        case .needsApproval: launchRow.update(.denied, detail: localised("macOS wants this allowed in Login Items.", "macOS хочет, чтобы это разрешили в объектах входа."), action: localised("Open Settings", "Открыть настройки"))
        case .notRegistered: launchRow.update(.notAsked, detail: localised("So a meeting is never missed.", "Чтобы ни одна встреча не пропала."))
        case .unavailable: launchRow.update(.notAsked, detail: localised("Only Amanu.app can register itself; this is a bare build.", "Зарегистрировать себя может только Amanu.app, а это голая сборка."))
        }
        micRow.update(SetupPermissions.microphone())
        let calendarState = calendarAccess
        calendarRow.update(calendarState, action: calendarState == .granted ? localised("Choose Calendars…", "Выбрать календари…") : nil)
        if toneRefused, isRecording?() != true { toneRefused = false }
        switch systemAudio {
        case _ where toneRefused: audioRow.update(.denied, detail: localised("not while a recording is running — the test tone would play into the call", "не во время записи — тестовый тон прозвучит в звонке"))
        case .heard: audioRow.update(.granted, note: SetupState.systemAudioHeardAt().map { localised("heard the tone · ", "тон услышан · ") + Self.day.string(from: $0) } ?? localised("heard the tone", "тон услышан"), action: localised("Test again", "Проверить ещё раз"))
        case .silent: audioRow.update(.denied, detail: localised("Recorded silence. Check the grant, or turn the volume up, and test again.", "Записалась тишина. Проверьте разрешение или прибавьте громкость и попробуйте снова."))
        case .refused(let why): audioRow.update(.denied, detail: why)
        case nil: audioRow.update(.notAsked)
        }
        let config = Config.raw(), summary = Config.summary(), liveOn = Config.liveTranscriptionEnabled()
        refreshTranscription()
        refreshLanguage()
        if liveModelStore.isReady(language: LiveTranscriptionLanguage.prompt(for: Config.transcriptionLanguageHint())) {
            (liveStatus.stringValue, liveStatus.textColor) = (Self.downloaded(modelStorage.liveModel()), NSColor.systemGreen)
        } else if !liveDownloading, liveOn, liveStatus.stringValue.isEmpty {
            (liveStatus.stringValue, liveStatus.textColor) = (localised("about 600 MB — downloads when switched on", "около 600 МБ — скачается при включении"), NSColor.secondaryLabelColor)
        } else if !liveOn {
            (liveStatus.stringValue, liveStatus.textColor) = (localised("optional", "по желанию"), NSColor.secondaryLabelColor)
        }
        recordingsPath.stringValue = Home.current.abbreviating(Config.resolveRoot(cliOverride: nil).path)
        summaryCards.select(SetupSelection.summaryChoice(backend: summary.backend))
        if summary.backend == "anthropic-api" || summary.backend == "openai-api" { keyProvider.selectedSegment = summary.backend == "anthropic-api" ? 1 : (summary.openAICompatible ? 2 : 0) }
        for (field, text) in [(summaryOpenAIBaseURL, summary.openAIBaseURL), (summaryOpenAIModel, summary.openAIModel), (summaryOllamaBaseURL, summary.ollamaBaseURL), (summaryOllamaModel, summary.ollamaModel)] { field.stringValue = text }
        showKeyProvider()
        summaryCards.cards.forEach { $0.isEnabled = summary.enabled }
        for (toggle, on) in [(keepAudio, Config.keepAudio()), (liveTranscription, liveOn), (summariesOn, summary.enabled), (menuBarIcon, Config.menuBarIcon()), (dockIcon, Config.dockIcon()), (autoRecord, Config.flag(.autoRecordEnabled, in: config)), (analytics, AnalyticsIdentity.isEnabled())] { toggle.state = on ? .on : .off }
        noIconsNote.stringValue = Self.noIconsNote(menuBar: Config.menuBarIcon(), dock: Config.dockIcon())
        noIconsNote.isHidden = noIconsNote.stringValue.isEmpty
        let problems = showsConfigProblems ? Config.problems() : []
        configProblems.stringValue = problems.map(\.explanation).joined(separator: "\n")
        configProblems.isHidden = problems.isEmpty
        highlightNextGrant()
        onStateChange?()
    }

    private func refreshTranscription() {
        let choice = transcriptionChoice
        provider = choice.provider
        pendingProvider = TranscriptionChoice.stillPending(pendingProvider) { Credentials.hasTranscriptionKey(for: $0) }
        if let replacing = replacingProvider, !Credentials.hasTranscriptionKey(for: replacing) { replacingProvider = nil }
        cloudSwitch.state = choice.cloud ? .on : .off
        providerCards.select(pendingProvider ?? provider)
        for card in providerCards.cards {
            let known = Credentials.hasTranscriptionKey(for: card.id)
            card.report(known ? localised("key works", "ключ работает") : localised("no key yet", "ключа ещё нет"), good: known)
            card.showLink(!known)
            card.showChangeKey(known)
        }
        cloudKey.placeholderString = (pendingProvider ?? replacingProvider ?? provider) == "openai" ? "sk-…" : localised("paste key", "вставьте ключ")
        if let prompt = TranscriptionChoice.keyPrompt(pending: pendingProvider, replacing: replacingProvider, inForce: provider, cloudOn: choice.cloud) { cloudKeyStatus.stringValue = prompt }
        else if cloudKeyStatus.stringValue == Self.checkingKey { cloudKeyStatus.stringValue = "" }
        cloudStatus.stringValue = TranscriptionChoice.rowNeedsKey(pending: pendingProvider, cloudOn: choice.cloud) ? localised("needs a key", "нужен ключ") : ""
        keyLine.isHidden = !TranscriptionChoice.showsKeyField(pending: pendingProvider, replacing: replacingProvider, inForceHasKey: Credentials.hasTranscriptionKey(for: provider))
        localSwitch.isEnabled = Platform.supportsAnyLocalEngine
        localSwitch.state = choice.local ? .on : .off
        localEngineCards.select(choice.localEngine)
        for card in localEngineCards.cards {
            let supported = Platform.supportsLocalEngine(card.id)
            card.isEnabled = supported
            guard supported else {
                card.report(localised("needs Apple Silicon", "нужен Apple Silicon"))
                localDownloadButtons[card.id]?.isHidden = true
                continue
            }
            let model = localModel(card.id), ready = card.id == "parakeet" ? parakeetIsHere() : model.isDownloaded, busy = !ready && localModelIsDownloading(card.id)
            card.report(ready ? (model.bytes > 0 ? Self.downloaded(model) : localised("downloaded", "скачана")) : busy ? localised("downloading · about \(localModelMegabytes(card.id)) MB", "скачивание · около \(localModelMegabytes(card.id)) МБ") : (localDownloadErrors[card.id] ?? ""), good: ready)
            localDownloadButtons[card.id]?.isHidden = ready || busy
        }
        if !localEngineCards.cards.contains(where: { localModelIsDownloading($0.id) }) { hideProgressBar(clearStatus: true) }
    }

    private func localModel(_ id: String) -> ModelStorage.Model { id == "whisper" ? modelStorage.whisperModel() : id == "gigaam" ? modelStorage.gigaAMModel() : modelStorage.parakeet(version: ParakeetEngine.configuredVersion()) }
    private func localModelIsDownloading(_ id: String) -> Bool { id == "parakeet" ? parakeetDownload != nil : verifiedDownloads[id] != nil }
    private func localModelMegabytes(_ id: String) -> Int { ["whisper": 550, "gigaam": 260][id] ?? Self.parakeetMegabytes }
    private static func downloaded(_ model: ModelStorage.Model) -> String { localised("downloaded · ", "скачана · ") + ModelStorage.describe(bytes: model.bytes) }
    private func highlightNextGrant() {
        let pending: AccessRow? = SetupPermissions.needsStartAtLogin ? launchRow : SetupPermissions.microphone() != .granted ? micRow : (SetupPermissions.needsSystemAudioTest(systemAudio) || systemAudio == .silent) ? audioRow : nil
        [launchRow, micRow, audioRow, calendarRow].forEach { $0.setAttention($0 === pending) }
    }

    var progress: SetupProgress {
        let live = Config.liveTranscriptionEnabled()
        return SetupProgress(.init(loginItem: LoginItem.status(), microphone: SetupPermissions.microphone(), systemAudio: systemAudio, missingLocalModel: localModelIsWantedAndMissing ? transcriptionChoice.localEngine : nil, localModelDownloading: parakeetDownload != nil || !verifiedDownloads.isEmpty, liveModelWanted: live, liveModelReady: live && liveModelStore.isReady(language: LiveTranscriptionLanguage.prompt(for: Config.transcriptionLanguageHint())), liveModelDownloading: liveDownloading, summaryToolMissing: chosenSummaryIsMissing))
    }
    var nextAction: (() -> Void)? {
        switch progress.next {
        case .startAtLogin: { [weak self] in self?.startAtLogin() }
        case .askMicrophone: { [weak self] in Task { await self?.askMicrophone() } }
        case .testSystemAudio: { [weak self] in Task { await self?.testSystemAudio() } }
        case .downloadLocalModel: { [weak self] in self?.downloadLocalIfNeeded() }
        case .downloadLiveModel: { [weak self] in self?.downloadLiveModel() }
        case nil: nil
        }
    }
    typealias Missing = SetupProgress.Missing
    var outstanding: [Missing] { progress.outstanding }
    var outstandingSentence: String { progress.sentence }
    nonisolated static func sentence(for outstanding: [Missing]) -> String { SetupProgress.sentence(for: outstanding) }
    var isDownloading: Bool { progress.isDownloading }
    var nextActionTitle: String { progress.nextTitle }
}
