import Foundation

enum AnalyticsIdentity {
    static var path: URL { Home.current.analyticsIdentityFile }

    static func isEnabled() -> Bool {
        switch Config.file() {
        case .absent: isEnabled(in: [:])
        case .parsed(let json): isEnabled(in: json)
        case .unreadable: false
        }
    }

    static func isEnabled(in json: [String: Any]) -> Bool { Config.flag(.analytics, in: json) }

    static func identifier(at url: URL = path) -> String {
        if let existing = readJSON(at: url)?["id"] as? String, !existing.isEmpty { return existing }
        let fresh = UUID().uuidString
        _ = writeJSON(["id": fresh, "created_at": ISO8601DateFormatter().string(from: Date())], to: url)
        return fresh
    }

    static func isFirstRun(at url: URL = path) -> Bool {
        !FileManager.default.fileExists(atPath: url.path)
    }

    static func markVersionSeen(_ version: String, at url: URL = path) -> Bool {
        guard !version.isEmpty else { return false }
        var json = readJSON(at: url) ?? [:]
        var seen = json["versions_seen"] as? [String] ?? []
        guard !seen.contains(version) else { return false }
        seen.append(version)
        json["versions_seen"] = seen
        return writeJSON(json, to: url)
    }

    private static func readJSON(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func writeJSON(_ json: [String: Any], to url: URL) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) else { return false }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return (try? data.write(to: url, options: .atomic)) != nil
    }
}
