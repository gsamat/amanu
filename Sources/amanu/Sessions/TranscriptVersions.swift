import CryptoKit
import Foundation

enum TranscriptVersions {
    static let requestFile = "transcribe.requested"
    struct Version {
        let dir: URL, engine: String, model: String, createdAt: Date, state: SessionInventory.Step, isCurrent: Bool, isRequest: Bool
        var title: String {
            let name = TranscriptVersions.engineName(engine)
            if isRequest { return "\(name) · \(state.described)" }
            let f = DateFormatter()
            f.locale = Locale(identifier: localised("en_US", "ru_RU"))
            f.dateStyle = .medium
            f.timeStyle = .medium
            return "\(name) · \(f.string(from: createdAt))"
        }
    }
    static func isRequested(_ dir: URL) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(requestFile).path) }
    static func read(_ dir: URL) -> [Version] {
        let currentID = (try? Data(contentsOf: dir.appendingPathComponent("transcript.json"))).map(id)
        var versions = ((try? FileManager.default.contentsOfDirectory(at: dir.appendingPathComponent("transcripts"), includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
            .compactMap { $0.lastPathComponent == currentID ? nil : version(in: $0, current: false) }
            .sorted { ($0.createdAt, $0.dir.path) < ($1.createdAt, $1.dir.path) }
        if let current = version(in: dir, current: true) { versions.append(current) }
        if isRequested(dir) {
            let reqURL = dir.appendingPathComponent(requestFile)
            let engine = (try? String(contentsOf: reqURL, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
            let created = (try? reqURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            versions.append(Version(dir: dir, engine: engine ?? Config.transcriptionEngine(), model: "", createdAt: created, state: requestState(dir), isCurrent: false, isRequest: true))
        }
        return versions
    }
    static func requestState(_ dir: URL) -> SessionInventory.Step {
        if let failure = SessionState.value(dir, SessionState.Key.transcriptionFailed) as? String { return .failed(failure) }
        return SessionState.value(dir, SessionState.Key.transcriptionDeferred) as? Bool == true ? .deferred : Config.transcriptionEnabled() ? .pending : .off
    }
    private static func version(in dir: URL, current: Bool) -> Version? {
        PostProcessor.readTranscript(dir).map { Version(dir: dir, engine: $0.engine, model: $0.model, createdAt: creationDate($0.created_at), state: .done, isCurrent: current, isRequest: false) }
    }
    private static func creationDate(_ value: String) -> Date {
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return precise.date(from: value) ?? ISO8601DateFormatter().date(from: value) ?? .distantPast
    }
    private static func id(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    @discardableResult
    static func archiveCurrent(_ dir: URL) throws -> URL? {
        let fm = FileManager.default, current = dir.appendingPathComponent("transcript.json")
        guard fm.fileExists(atPath: current.path) else { return nil }
        let data = try Data(contentsOf: current), archives = dir.appendingPathComponent("transcripts")
        try fm.createDirectory(at: archives, withIntermediateDirectories: true)
        let destination = archives.appendingPathComponent(id(data))
        if fm.fileExists(atPath: destination.path) { return destination }
        let staging = archives.appendingPathComponent(".\(UUID().uuidString)")
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        for file in ["transcript.json", "transcript.md", SpeakerNames.file, "summary.md", "meta.json"] {
            let source = dir.appendingPathComponent(file)
            if fm.fileExists(atPath: source.path) { try fm.copyItem(at: source, to: staging.appendingPathComponent(file)) }
        }
        if var meta = SessionState.read(staging) {
            meta["transcript_session_name"] = dir.lastPathComponent
            try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]).write(to: staging.appendingPathComponent("meta.json"), options: .atomic)
        }
        try fm.moveItem(at: staging, to: destination)
        return destination
    }
    static func commit(_ transcript: Transcript, to dir: URL) throws {
        if !isRequested(dir) { return try transcript.write(to: dir) }
        let fm = FileManager.default, archive = try archiveCurrent(dir)
        let files = ["transcript.md", "transcript.json", SpeakerNames.file, "meta.json"]
        let previous = Dictionary(uniqueKeysWithValues: files.map { ($0, try? Data(contentsOf: dir.appendingPathComponent($0))) })
        let manual = SpeakerNames.read(from: dir)?.manual ?? [:]
        do {
            let speakersURL = dir.appendingPathComponent(SpeakerNames.file)
            if !manual.isEmpty { try SpeakerNames(speakers: manual).write(to: dir) }
            else if fm.fileExists(atPath: speakersURL.path) { try fm.removeItem(at: speakersURL) }
            try transcript.write(to: dir)
            try SessionState.amend(dir, with: [
                SessionState.Key.summaryStale: archive != nil && fm.fileExists(atPath: dir.appendingPathComponent("summary.md").path) ? true : nil,
                SessionState.Key.speakersStatus: nil, SessionState.Key.summaryStatus: nil, SessionState.Key.speakersFailedFor: nil,
                SessionState.Key.summaryFailedFor: nil, SessionState.Key.speakersDeferrals: nil, SessionState.Key.summaryDeferrals: nil,
                SessionState.Key.transcriptionFailed: nil, SessionState.Key.transcriptionAttempts: nil, SessionState.Key.transcriptionDeferred: nil,
            ])
            try fm.removeItem(at: dir.appendingPathComponent(requestFile))
        } catch {
            for file in files {
                let url = dir.appendingPathComponent(file)
                if let data = previous[file] ?? nil { try? data.write(to: url, options: .atomic) } else { try? fm.removeItem(at: url) }
            }
            throw error
        }
    }
    private static func engineName(_ id: String) -> String {
        switch id {
        case "local", "parakeet": "Parakeet"
        case "whisper": "Whisper"
        case "gigaam": "GigaAM"
        case "assemblyai": "AssemblyAI"
        case "openai": "OpenAI"
        case "elevenlabs": "ElevenLabs"
        case "auto": localised("Automatic", "Автоматически")
        default: id
        }
    }
}
