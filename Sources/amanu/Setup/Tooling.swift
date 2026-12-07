import Foundation

enum Tooling {
    struct Found: Equatable {
        let name: String
        let path: String
        let version: String?
        var runs: Bool { version != nil }
    }

    static func path(for name: String) -> String? { Home.current.discoversTools ? cache.path(for: name) : nil }

    static func probe(_ name: String) -> Found? {
        path(for: name).map { Found(name: name, path: $0, version: cache.version(of: name, at: $0)) }
    }

    static func forget() { cache.clear() }

    static func ollamaModels() async -> [OllamaClient.Model]? {
        guard Home.current.discoversTools else { return nil }
        return try? await OllamaClient.listModels(baseURL: Config.summary().ollamaBaseURL)
    }

    private static let cache = Cache()

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var paths: [String: String?] = [:]
        private var versions: [String: String?] = [:]

        func clear() {
            lock.withLock {
                paths = [:]
                versions = [:]
            }
        }

        func path(for name: String) -> String? { cached(name, in: \.paths) { Tooling.search(for: name) } }
        func version(of name: String, at path: String) -> String? { cached(name, in: \.versions) { Tooling.askVersion(of: path) } }

        private func cached(_ key: String, in map: ReferenceWritableKeyPath<Cache, [String: String?]>, compute: () -> String?) -> String? {
            if let known = lock.withLock({ self[keyPath: map][key] }) { return known }
            let value = compute()
            lock.withLock { self[keyPath: map][key] = value }
            return value
        }
    }

    private static func search(for name: String) -> String? {
        let candidates = [
            Home.current.url.appendingPathComponent(".local/bin/\(name)").path,
            "/opt/homebrew/bin/\(name)",
            "/usr/local/bin/\(name)",
        ] + (name == "codex" ? ["/Applications/ChatGPT.app/Contents/Resources/codex"] : [])
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? fromLoginShell(name)
    }

    private static func fromLoginShell(_ name: String) -> String? {
        let envShell = ProcessInfo.processInfo.environment["SHELL"]
        let shell = envShell.flatMap { $0.isEmpty ? nil : $0 }
            ?? getpwuid(getuid()).flatMap { $0.pointee.pw_shell }.map { String(cString: $0) }
            ?? "/bin/zsh"
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: shell),
              let output = run(shell, ["-lic", "command -v \"$1\"", "_", name], timeout: 8) else { return nil }
        return output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .last { $0.hasPrefix("/") && fm.isExecutableFile(atPath: $0) }
    }

    private static func askVersion(of path: String) -> String? {
        guard let output = run(path, ["--version"], timeout: 20),
              let line = output.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) else { return nil }
        return String(line.prefix(60))
    }

    private static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval) -> String? {
        guard let result = try? Subprocess.runSync(executable: executable, arguments: arguments, timeout: timeout), result.status == 0 else { return nil }
        return String(decoding: result.stdout, as: UTF8.self)
    }
}
