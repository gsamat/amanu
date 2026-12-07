import Foundation

enum SetupState {
    static let current = 1
    static var path: URL { Home.current.setupFile }

    static func completedVersion(at stateURL: URL = path) -> Int? { read(at: stateURL)?["version"] as? Int }
    static func isPending(at stateURL: URL = path) -> Bool { (completedVersion(at: stateURL) ?? 0) < current }
    static var isPending: Bool { isPending(at: path) }

    @discardableResult
    static func markCompleted(at stateURL: URL = path) -> Bool {
        let wasPending = isPending(at: stateURL)
        write(["version": current, "completed_at": ISO8601DateFormatter().string(from: Date())], at: stateURL)
        guard wasPending else { return false }
        Analytics.track(.setupCompleted, [.setupVersion: .number(Double(current))])
        return true
    }

    static func rememberSystemAudioHeard(now: Date = Date(), at stateURL: URL = path) {
        write(["system_audio_heard_at": ISO8601DateFormatter().string(from: now)], at: stateURL)
    }

    static func systemAudioHeardAt(at stateURL: URL = path) -> Date? {
        (read(at: stateURL)?["system_audio_heard_at"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }
    }

    static func reset(at stateURL: URL = path) {
        guard let heard = read(at: stateURL)?["system_audio_heard_at"],
              let rewritten = try? JSONSerialization.data(withJSONObject: ["system_audio_heard_at": heard], options: [.prettyPrinted, .sortedKeys]) else {
            try? FileManager.default.removeItem(at: stateURL)
            return
        }
        try? rewritten.write(to: stateURL, options: .atomic)
    }

    private static func read(at stateURL: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: stateURL) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func write(_ values: [String: Any], at stateURL: URL) {
        var json = read(at: stateURL) ?? [:]
        values.forEach { json[$0.key] = $0.value }
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) else { return }
        try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: stateURL, options: .atomic)
    }
}
