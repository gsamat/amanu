import AppKit

@MainActor final class MenuBarController {
    enum State: Equatable { case idle, recording, paused }

    private let menu: NSMenu, handlers: [ObjectIdentifier: @MainActor (MenuBarController) -> Void]
    private var statusItem: NSStatusItem?, state: State = .idle, elapsed: String?
    private let stateLabel: NSMenuItem, transcriptionLabel: NSMenuItem, configProblemItem: NSMenuItem, toggleItem: NSMenuItem, pauseItem: NSMenuItem
    private let autoRecordItem: NSMenuItem, autoRecordStatus: NSMenuItem, updatesItem: NSMenuItem, setupItem: NSMenuItem

    var onToggle: (() -> Void)?, onTogglePause: (() -> Void)?, onToggleAutoRecord: (() -> Void)?, onOpenFolder: (() -> Void)?
    var onShowRecordings: (() -> Void)?, onImport: (() -> Void)?, onShowWindow: (() -> Void)?, onShowSettings: (() -> Void)?
    var onShowSetup: (() -> Void)?, onCheckForUpdates: (() -> Void)?, onShowAbout: (() -> Void)?, onQuit: (() -> Void)?

    init(visible: Bool = true) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.font = NSFont.menuFont(ofSize: 0).tabularFigures
        var handlers: [ObjectIdentifier: @MainActor (MenuBarController) -> Void] = [:]
        @discardableResult
        func add(_ title: String = "", key: String = "", enabled: Bool = true, hidden: Bool = false, handler: (@MainActor (MenuBarController) -> Void)? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: handler == nil ? nil : #selector(MenuBarController.itemClicked(_:)), keyEquivalent: key)
            item.isEnabled = enabled
            item.isHidden = hidden
            if let handler { handlers[ObjectIdentifier(item)] = handler }
            menu.addItem(item)
            return item
        }
        stateLabel = add(localised("ready", "готов"), enabled: false)
        transcriptionLabel = add(enabled: false, hidden: true)
        configProblemItem = add(hidden: true) { $0.onShowSettings?() }
        menu.addItem(.separator())
        toggleItem = add(localised("Start recording", "Начать запись"), key: "r") { $0.onToggle?() }
        pauseItem = add(localised("Pause", "Пауза"), key: "p", enabled: false) { $0.onTogglePause?() }
        menu.addItem(.separator())
        autoRecordItem = add(localised("Record meetings automatically", "Записывать встречи автоматически")) { $0.onToggleAutoRecord?() }
        autoRecordStatus = add(enabled: false, hidden: true)
        menu.addItem(.separator())
        add(localised("Show Amanu window", "Показать окно amanu"), key: "w") { $0.onShowWindow?() }
        add(localised("Open recordings folder", "Открыть папку записей"), key: "o") { $0.onOpenFolder?() }
        add(localised("Manage recordings…", "Управление записями…"), key: "l") { $0.onShowRecordings?() }
        add(localised("Import…", "Импортировать…"), key: "i") { $0.onImport?() }
        add(localised("Settings…", "Настройки…"), key: ",") { $0.onShowSettings?() }
        setupItem = add(localised("Setup…", "Первая настройка…")) { $0.onShowSetup?() }
        updatesItem = add(localised("Check for updates…", "Проверить обновления…"), hidden: true) { $0.onCheckForUpdates?() }
        add(localised("About Amanu", "О программе amanu")) { $0.onShowAbout?() }
        menu.addItem(.separator())
        add(localised("Quit Amanu", "Завершить amanu"), key: "q") { $0.onQuit?() }
        self.menu = menu
        self.handlers = handlers
        for item in menu.items where item.action != nil { item.target = self }
        update(state: .idle, elapsed: nil)
        setVisible(visible)
    }

    func setVisible(_ visible: Bool) {
        guard visible != (statusItem != nil) else { return }
        if visible {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.menu = menu
            item.button?.imagePosition = .imageLeft
            if let button = item.button, let font = button.font { button.font = font.tabularFigures }
            statusItem = item
            update(state: state, elapsed: elapsed)
        } else {
            statusItem.map(NSStatusBar.system.removeStatusItem)
            statusItem = nil
        }
    }

    var isVisible: Bool { statusItem != nil }
    func updatesAvailable(_ available: Bool) { updatesItem.isHidden = !available }
    func setupAvailable(_ available: Bool) { setupItem.isHidden = !available }
    var offeredItemTitles: [String] { menu.items.filter { !$0.isHidden }.map(\.title) }
    var statusItemTitle: String { statusItem?.button?.title ?? "" }

    @discardableResult
    func performOfferedItem(titled title: String) -> Bool {
        guard let item = menu.items.first(where: { !$0.isHidden && $0.title == title }), let action = item.action else { return false }
        return NSApplication.shared.sendAction(action, to: item.target, from: item)
    }

    func update(state: State, elapsed: String?) {
        self.state = state
        self.elapsed = elapsed
        let time = elapsed ?? "0:00"
        let (label, toggle, pause, canPause, color, title): (String, String, String, Bool, NSColor?, String) = switch state {
        case .idle: (localised("ready", "готов"), localised("Start recording", "Начать запись"), localised("Pause", "Пауза"), false, nil, "")
        case .recording: (localised("● recording · ", "● запись · ") + time, localised("Stop recording", "Остановить запись"), localised("Pause", "Пауза"), true, .systemRed, " \(time)")
        case .paused: (localised("❙❙ paused · ", "❙❙ пауза · ") + time, localised("Stop recording", "Остановить запись"), localised("Resume", "Продолжить"), true, .systemOrange, " " + time + localised(" paused", " пауза"))
        }
        stateLabel.title = label
        toggleItem.title = toggle
        pauseItem.title = pause
        pauseItem.isEnabled = canPause
        statusItem?.button?.image = FeatherIcon.image(size: 16, color: color)
        statusItem?.button?.title = title
    }

    func updateTranscription(_ text: String?) {
        transcriptionLabel.title = text ?? ""
        transcriptionLabel.isHidden = text == nil
    }
    func updateConfigProblem(_ headline: String?) {
        configProblemItem.title = headline.map { "⚠︎ " + $0 } ?? ""
        configProblemItem.isHidden = headline == nil
    }
    func updateAutoRecord(enabled: Bool, decision: String?) {
        autoRecordItem.state = enabled ? .on : .off
        autoRecordStatus.title = decision.map { "   \($0)" } ?? ""
        autoRecordStatus.isHidden = !enabled || decision == nil
    }
    @objc private func itemClicked(_ sender: NSMenuItem) { handlers[ObjectIdentifier(sender)]?(self) }
}
