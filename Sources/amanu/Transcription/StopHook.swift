import Foundation

enum StopHook {
    static let key = "on_stop_hook"
    static let owed = "owed"
    static let fired = "fired"

    static func owe(_ dir: URL) { SessionState.update(dir, with: [key: owed]) }

    @discardableResult
    static func fireIfOwed(_ dir: URL, command: @autoclosure () -> String? = Config.onStop()) -> Bool {
        guard SessionState.value(dir, key) as? String == owed else { return false }
        if let reason = Config.unreadableReason {
            appendSessionLog("on_stop hook waits — config.json can't be read (\(reason))", to: dir)
            return false
        }
        guard (try? SessionClaim.acquire(dir, stage: .finish)) != nil else { return false }
        defer { SessionClaim.release(dir) }
        guard SessionState.value(dir, key) as? String == owed else { return false }
        SessionState.update(dir, with: [key: fired])
        guard let command = command() else { return false }
        run(command, in: dir)
        return true
    }

    private static func run(_ command: String, in dir: URL) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "\(command) \"$0\"", dir.path]
        task.currentDirectoryURL = dir
        do {
            try task.run()
            appendSessionLog("on_stop hook started", to: dir)
        } catch {
            appendSessionLog("on_stop hook failed to launch: \(error)", to: dir)
        }
    }
}
