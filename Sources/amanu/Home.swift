import Darwin
import Foundation

struct Home: Sendable {
    let url: URL
    let environment: [String: String]?
    let discoversTools: Bool
    let languageModels: (@Sendable (_ preference: String) -> [LLMBackend])?

    static var current: Home { scoped ?? process }
    @TaskLocal static var scoped: Home?
    static let process: Home = runsInsideTests ? .sandbox() : .person

    static var person: Home {
        Home(url: FileManager.default.homeDirectoryForCurrentUser, environment: nil, discoversTools: true, languageModels: nil)
    }

    static func sandbox(
        at url: URL = FileManager.default.temporaryDirectory.appendingPathComponent("amanu-home-\(UUID().uuidString)", isDirectory: true),
        languageModels: @escaping @Sendable (_ preference: String) -> [LLMBackend] = { _ in [] }
    ) -> Home {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return Home(url: url, environment: [:], discoversTools: false, languageModels: languageModels)
    }

    static let runsInsideTests: Bool = {
        var info = Dl_info()
        guard dladdr(#dsohandle, &info) != 0, let name = info.dli_fname else { return false }
        return String(cString: name).contains(".xctest/")
    }()

    func variable(_ name: String) -> String? {
        (environment ?? ProcessInfo.processInfo.environment)[name]
    }

    var configDirectory: URL { url.appendingPathComponent(".config/amanu", isDirectory: true) }
    var configFile: URL { configDirectory.appendingPathComponent("config.json") }
    var setupFile: URL { configDirectory.appendingPathComponent("setup.json") }
    var analyticsIdentityFile: URL { configDirectory.appendingPathComponent("analytics.json") }
    var analyticsPendingFile: URL { configDirectory.appendingPathComponent("analytics-pending.json") }
    var keysDirectory: URL { configDirectory.appendingPathComponent("keys", isDirectory: true) }
    var defaultRecordings: URL { url.appendingPathComponent("Recordings", isDirectory: true) }
    var cliTranscriptions: URL { url.appendingPathComponent("Library/Application Support/amanu/cli-transcriptions", isDirectory: true) }

    func sharedKeyFiles(for service: String) -> [URL] {
        ["token", "api_key"].map { url.appendingPathComponent(".config/\(service)/\($0)") }
    }

    func expanding(_ path: String, isDirectory: Bool = false) -> URL {
        let expanded = if path == "~" {
            url.path
        } else if path.hasPrefix("~/") {
            url.appendingPathComponent(String(path.dropFirst(2))).path
        } else {
            (path as NSString).expandingTildeInPath
        }
        return URL(fileURLWithPath: expanded, isDirectory: isDirectory)
    }

    func abbreviating(_ path: String) -> String {
        let home = url.path
        guard path == home || path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }
}
