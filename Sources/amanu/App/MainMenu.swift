import AppKit

extension Run {
    @MainActor
    static func mainMenu(settingsTarget: AppDelegate) -> NSMenu {
        let main = NSMenu()

        func item(_ en: String, _ ru: String, _ action: Selector, key: String = "", target: AnyObject? = nil) -> NSMenuItem {
            let menuItem = NSMenuItem(title: localised(en, ru), action: action, keyEquivalent: key)
            menuItem.target = target
            return menuItem
        }

        func addMenu(_ title: String = "", _ items: [NSMenuItem]) {
            let top = NSMenuItem()
            let menu = NSMenu(title: title)
            items.forEach { menu.addItem($0) }
            top.submenu = menu
            main.addItem(top)
        }

        let setup = item("Setup…", "Первая настройка…", #selector(AppDelegate.showSetupClicked(_:)), target: settingsTarget)
        settingsTarget.setupItem = setup
        setup.isHidden = !SetupState.isPending

        addMenu("", [
            item("About Amanu", "О программе amanu", #selector(AppDelegate.showAboutClicked(_:)), target: settingsTarget),
            .separator(),
            item("Settings…", "Настройки…", #selector(AppDelegate.showSettingsClicked(_:)), key: ",", target: settingsTarget),
            setup,
            item("Check for updates…", "Проверить обновления…", #selector(AppDelegate.checkForUpdatesClicked(_:)), target: settingsTarget),
            .separator(),
            item("Quit Amanu", "Завершить amanu", #selector(NSApplication.terminate(_:)), key: "q"),
        ])

        addMenu(localised("File", "Файл"), [
            item("Import…", "Импортировать…", #selector(AppDelegate.importClicked(_:)), key: "i", target: settingsTarget),
        ])

        addMenu(localised("Edit", "Правка"), [
            item("Cut", "Вырезать", #selector(NSText.cut(_:)), key: "x"),
            item("Copy", "Копировать", #selector(NSText.copy(_:)), key: "c"),
            item("Paste", "Вставить", #selector(NSText.paste(_:)), key: "v"),
            item("Select All", "Выделить всё", #selector(NSText.selectAll(_:)), key: "a"),
        ])

        addMenu(localised("Window", "Окно"), [
            item("Close", "Закрыть", #selector(NSWindow.performClose(_:)), key: "w"),
            item("Minimise", "Убрать в Dock", #selector(NSWindow.performMiniaturize(_:)), key: "m"),
        ])

        return main
    }
}
