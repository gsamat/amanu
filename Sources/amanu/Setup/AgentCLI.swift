import Foundation

enum AgentCLI {
    static var path: URL { Home.current.url.appendingPathComponent(".local/bin/amanu") }
    static let managedCLIs = [URL(fileURLWithPath: "/opt/homebrew/bin/amanu"), URL(fileURLWithPath: "/usr/local/bin/amanu")]

    @discardableResult
    static func install(at cli: URL = path, to executable: URL = Runtime.executableURL, managedCLIs: [URL] = managedCLIs, persistent: Bool = Runtime.supportsPersistentFeatures, now: Date = Date()) -> Result<Bool, Error> {
        guard persistent else { return .success(false) }
        let target = executable.resolvingSymlinksInPath()
        guard !managedCLIs.contains(where: { $0.resolvingSymlinksInPath() == target }) else { return .success(false) }
        return link(at: cli, to: executable, now: now)
    }

    static func link(at cli: URL, to executable: URL, now: Date) -> Result<Bool, Error> {
        Result {
            let fm = FileManager.default
            if let existing = try? fm.destinationOfSymbolicLink(atPath: cli.path) {
                guard existing != executable.path else { return false }
                try fm.removeItem(at: cli)
            } else if fm.fileExists(atPath: cli.path) {
                let day = stamp(now)
                var backup = cli.appendingPathExtension("legacy-\(day)")
                var attempt = 2
                while fm.fileExists(atPath: backup.path) {
                    backup = cli.appendingPathExtension("legacy-\(day)-\(attempt)")
                    attempt += 1
                }
                try fm.moveItem(at: cli, to: backup)
            }
            try fm.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(at: cli, withDestinationURL: executable)
            return true
        }
    }

    private static func stamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay]
        return formatter.string(from: date)
    }
}
