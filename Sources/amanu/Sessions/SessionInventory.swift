import Foundation

enum SessionInventory {
    enum Step: Equatable {
        case done, pending, deferred, failed(String), off
        var isOutstanding: Bool { self == .pending || self == .deferred }
        var isFailed: Bool { if case .failed = self { true } else { false } }
        var label: String {
            switch self {
            case .done: "done"
            case .pending: "pending"
            case .deferred: "deferred"
            case .failed: "failed"
            case .off: "off"
            }
        }
        var described: String {
            switch self {
            case .done: localised("done", "готово")
            case .pending: localised("pending", "в очереди")
            case .deferred: localised("deferred", "отложено")
            case .failed: localised("failed", "не вышло")
            case .off: localised("off", "выключено")
            }
        }
    }
    struct Item {
        let dir: URL, name: String, title: String?, started: Date?, duration: TimeInterval?, trigger: String?, engine: String?
        let transcript: Step, speakers: Step, summary: Step
        let namedSpeakers: (named: Int, total: Int)?, sizeBytes: Int64, hasAudio: Bool
        var isOutstanding: Bool { transcript.isOutstanding || speakers.isOutstanding || summary.isOutstanding }
        var postProcessingFailed: Bool { speakers.isFailed || summary.isFailed }
        var summaryLine: String {
            let names = namedSpeakers.flatMap { $0.total > 0 ? "\(speakers.label) \($0.named)/\($0.total)" : nil } ?? speakers.label
            return "\(started.map(Item.stamp.string(from:)) ?? name)\(duration.map { " \(Int($0 / 60))m" } ?? "")\(title.map { " \($0)" } ?? "")\n    transcript: \(transcript.label)\(engine.map { " (\($0))" } ?? "")  names: \(names)  summary: \(summary.label)"
        }
        static let stamp: DateFormatter = {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd HH:mm"
            return f
        }()
    }
    struct Sample { let label: String, name: String?, source: SpeakerNames.Source?, first: String, longest: String, turns: Int }
    static func scan(root: URL) -> [Item] { sessionFolders(in: root).reversed().compactMap(item(for:)) }
    static func sessionFolders(in root: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { !$0.lastPathComponent.hasPrefix(".") && FileManager.default.fileExists(atPath: $0.appendingPathComponent("meta.json").path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    static func item(for dir: URL) -> Item? { item(for: dir, policy: .configured(for: dir)) }
    static func item(for dir: URL, policy: PostProcessor.Policy) -> Item? {
        guard let meta = SessionState.read(dir) else { return nil }
        let transcript = PostProcessor.readTranscript(dir)
        let transcriptStep: Step = TranscriptVersions.isRequested(dir) ? TranscriptVersions.requestState(dir)
            : transcript != nil ? .done
            : (meta[SessionState.Key.transcriptionFailed] as? String).map(Step.failed) ?? (Config.transcriptionEnabled() ? .pending : .off)
        return Item(
            dir: dir, name: dir.lastPathComponent,
            title: (meta["title"] as? String) ?? ((meta["calendar"] as? [String: Any])?["title"] as? String),
            started: (meta["started"] as? String).flatMap(ISO8601DateFormatter().date(from:)),
            duration: (meta["duration_seconds"] as? Int).map(TimeInterval.init),
            trigger: meta["trigger"] as? String, engine: transcript.map { "\($0.engine)" }, transcript: transcriptStep,
            speakers: step(dir: dir, artifact: FileManager.default.fileExists(atPath: dir.appendingPathComponent(SpeakerNames.file).path), statusKey: SessionState.Key.speakersStatus, enabled: policy.names, blocked: transcriptStep != .done),
            summary: step(dir: dir, artifact: PostProcessor.hasCurrentSummary(dir, meta: meta), statusKey: SessionState.Key.summaryStatus, enabled: policy.summary, blocked: transcriptStep != .done),
            namedSpeakers: transcript.map { (named: SpeakerNames.read(from: dir)?.namedCount ?? 0, total: SpeakerNamer.orderedLabels(of: $0).count) },
            sizeBytes: size(of: dir), hasAudio: PostProcessor.obstacleToTranscribing(dir, meta: meta) == nil)
    }
    private static func step(dir: URL, artifact: Bool, statusKey: String, enabled: Bool, blocked: Bool) -> Step {
        if artifact { return .done }
        if !enabled { return .off }
        guard let status = SessionState.value(dir, statusKey) as? String else { return .pending }
        return status == SessionState.deferred ? .deferred : blocked ? .pending : .failed(status)
    }
    static func samples(transcript: Transcript, names: SpeakerNames?) -> [Sample] {
        SpeakerNamer.orderedLabels(of: transcript).map { label in
            let mine = transcript.segments.filter { $0.speaker == label }, entry = names?.speakers[label]
            return Sample(label: label, name: entry?.name, source: entry?.source, first: mine.first?.text ?? "", longest: mine.max { $0.text.count < $1.text.count }?.text ?? "", turns: mine.count)
        }
    }
    static func opening(of transcript: Transcript, names: SpeakerNames?, lines: Int = 8) -> String {
        transcript.segments.prefix(lines).map { "\(names?.speakers[$0.speaker]?.name ?? SpeakerNames.described(label: $0.speaker)): \($0.text)" }.joined(separator: "\n")
    }
    private static func size(of dir: URL) -> Int64 {
        ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}
