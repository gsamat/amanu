import Foundation

enum SessionState {
    enum Key {
        static let transcriptionFailed = "transcription_failed"
        static let transcriptionDeferred = "transcription_deferred"
        static let transcriptionAttempts = "transcription_attempts"
        static let transcriptionEngine = "transcription_engine"
        static let summaryStatus = "summary_status"
        static let transcriptOnly = "transcript_only"
        static let speakersStatus = "speakers_status"
        static let summaryFailedFor = "summary_failed_for"
        static let speakersFailedFor = "speakers_failed_for"
        static let summaryDeferrals = "summary_deferrals"
        static let summaryStale = "summary_stale"
        static let speakersDeferrals = "speakers_deferrals"
    }

    static let failed = "failed"
    static let deferred = "deferred"

    static func read(_ dir: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("meta.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json
    }

    static func value(_ dir: URL, _ key: String) -> Any? { read(dir)?[key] }

    enum StateError: Error, CustomStringConvertible {
        case unreadable(URL)
        case unwritable(URL, Error)

        var description: String {
            switch self {
            case .unreadable(let url): "can't read \(url.path)"
            case .unwritable(let url, let error): "can't write \(url.path): \(error)"
            }
        }
    }

    static func amend(_ dir: URL, with fields: [String: Any?]) throws {
        let url = dir.appendingPathComponent("meta.json")
        try SessionLock.withLock(dir) {
            guard var json = read(dir) else { throw StateError.unreadable(url) }
            for (key, value) in fields {
                if let value { json[key] = value } else { json.removeValue(forKey: key) }
            }
            do {
                try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
            } catch {
                throw StateError.unwritable(url, error)
            }
        }
    }

    @discardableResult
    static func update(_ dir: URL, with fields: [String: Any?]) -> Bool {
        do {
            try amend(dir, with: fields)
            return true
        } catch {
            appendSessionLog("couldn't record \(fields.keys.sorted().joined(separator: ", ")) in meta.json: \(error)", to: dir)
            return false
        }
    }
}
