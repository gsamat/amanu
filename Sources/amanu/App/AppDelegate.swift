import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    var onReopen: ((_ alreadyActive: Bool) -> Void)?
    var onTerminate: (() -> Void)?
    var onPrepareTermination: ((_ completion: @escaping () -> Void) -> Bool)?
    var onShowSettings: (() -> Void)?
    var onShowSetup: (() -> Void)?
    var onImport: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?
    var onShowAbout: (() -> Void)?
    var quitGate = QuitGate()
    var setupItem: NSMenuItem?

    private var becameActiveAt = Date.distantPast

    func applicationDidBecomeActive(_ notification: Notification) { becameActiveAt = Date() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        onReopen?(Date().timeIntervalSince(becameActiveAt) >= 0.3)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if case .ask(let elapsed) = quitGate.decide() {
            let running = AppController.format(elapsed)
            let alert = NSAlert()
            alert.messageText = localised(
                "Quit while a recording is running? It has been going for \(running).",
                "Выйти во время записи? Она идёт уже \(running).")
            alert.informativeText = localised(
                "Quitting stops the recording and saves it — nothing recorded so far is lost, and it will be transcribed like any other session. But nothing is recorded after this until amanu runs again.",
                "При выходе запись остановится и сохранится — записанное не пропадёт и будет расшифровано, как любая другая сессия. Но дальше, до следующего запуска amanu, ничего записываться не будет.")
            alert.addButton(withTitle: localised("Quit and save the recording", "Выйти и сохранить запись"))
            alert.addButton(withTitle: localised("Keep recording", "Продолжить запись"))
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        let deferred = onPrepareTermination? { sender.reply(toApplicationShouldTerminate: true) } ?? false
        return deferred ? .terminateLater : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
        Analytics.flushOnExit()
    }

    func setupAvailable(_ available: Bool) { setupItem?.isHidden = !available }

    @objc func showSettingsClicked(_ sender: Any?) { onShowSettings?() }
    @objc func showSetupClicked(_ sender: Any?) { onShowSetup?() }
    @objc func importClicked(_ sender: Any?) { onImport?() }
    @objc func checkForUpdatesClicked(_ sender: Any?) { onCheckForUpdates?() }
    @objc func showAboutClicked(_ sender: Any?) { onShowAbout?() }
}
