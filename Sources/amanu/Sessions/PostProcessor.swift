import Foundation

enum PostProcessor {
    struct Policy: Equatable {
        var names: Bool, summary: Bool
        static var configured: Policy { Policy(names: Config.speakerNames().enabled, summary: MeetingEgress.route(for: .summary) != nil) }
        static func configured(for dir: URL) -> Policy { SessionState.value(dir, SessionState.Key.transcriptOnly) as? Bool == true ? Policy(names: false, summary: false) : configured }
    }
    struct Work: Equatable {
        var names = false, summary = false
        var isEmpty: Bool { !names && !summary }
    }

    private static func hasFile(_ dir: URL, _ name: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path) }
    static func hasCurrentSummary(_ dir: URL, meta: [String: Any]? = nil) -> Bool { hasFile(dir, "summary.md") && (meta ?? SessionState.read(dir) ?? [:])[SessionState.Key.summaryStale] as? Bool != true }
    static func readTranscript(_ dir: URL) -> Transcript? { (try? Data(contentsOf: dir.appendingPathComponent("transcript.json"))).flatMap { try? JSONDecoder().decode(Transcript.self, from: $0) } }

    static func outstanding(_ dir: URL, policy: Policy? = nil, retryingFailed: Bool = false) -> Work {
        let policy = policy ?? .configured(for: dir)
        guard hasFile(dir, "transcript.json"), !TranscriptVersions.isRequested(dir) else { return Work() }
        let meta = SessionState.read(dir) ?? [:]
        func gaveUp(_ statusKey: String, _ fingerprintKey: String, _ purpose: MeetingEgress.Purpose) -> Bool {
            guard !retryingFailed, let status = meta[statusKey] as? String, status != SessionState.deferred else { return false }
            return (meta[fingerprintKey] as? String).map { $0 == MeetingEgress.fingerprint(for: purpose) } ?? true
        }
        return Work(
            names: policy.names && !hasFile(dir, SpeakerNames.file) && !gaveUp(SessionState.Key.speakersStatus, SessionState.Key.speakersFailedFor, .speakerNames),
            summary: policy.summary && !hasCurrentSummary(dir, meta: meta) && !gaveUp(SessionState.Key.summaryStatus, SessionState.Key.summaryFailedFor, .summary))
    }
    @discardableResult
    static func finish(_ dir: URL, policy: Policy? = nil, retryingFailed: Bool = false) async -> Work {
        func bail(_ message: String) -> Work {
            appendSessionLog(message, to: dir)
            return Work()
        }
        if let reason = Config.unreadableReason { return bail("post-processing waits — config.json can't be read (\(reason))") }
        let work = outstanding(dir, policy: policy, retryingFailed: retryingFailed)
        guard !work.isEmpty else { return work }
        do { try SessionClaim.acquire(dir, stage: .finish) } catch { return bail("post-processing skipped — \(error)") }
        defer { SessionClaim.release(dir) }
        guard let transcript = readTranscript(dir) else { return bail("post-processing skipped — can't read transcript.json") }
        let meta = SessionState.read(dir) ?? [:], calendar = meta["calendar"] as? [String: Any]
        let title = (meta["title"] as? String) ?? (calendar?["title"] as? String), attendees = calendar?["attendees"] as? [String] ?? [], app = meta["app"] as? String
        var names = SpeakerNames.read(from: dir)
        if work.names { names = await SpeakerNamer.name(transcript: transcript, title: title, attendees: attendees, app: app, into: dir) ?? names }
        if work.summary {
            let context = ["Meeting: \(title ?? dir.lastPathComponent)"] + (attendees.isEmpty ? [] : ["Participants: " + attendees.joined(separator: ", ")]) + (app.map { ["Recorded from: \($0)"] } ?? [])
            await Summarizer.summarize(transcript: transcript.named(with: names), context: context, into: dir)
        }
        return work
    }
    @discardableResult
    static func sweep(root: URL) async -> Int {
        guard Config.unreadableReason == nil else { return 0 }
        var finished = 0
        for dir in SessionInventory.sessionFolders(in: root) {
            if !(await finish(dir)).isEmpty { finished += 1 }
            StopHook.fireIfOwed(dir)
        }
        return finished
    }

    enum Obstacle: Equatable, CustomStringConvertible {
        case unreadable, audioDiscarded, audioGone
        private var text: (raw: String, loc: String) {
            switch self {
            case .unreadable: ("its meta.json can't be read", localised("its meta.json can't be read", "не читается её meta.json"))
            case .audioDiscarded: ("its audio was discarded after transcribing — keep_audio is off, so the transcript is all there is", localised("the audio was discarded after transcribing — keep_audio is off, so the transcript is all there is", "звук выбросили после расшифровки — keep_audio выключен, и кроме расшифровки ничего не осталось"))
            case .audioGone: ("the recording is no longer in the folder", localised("the recording is no longer in the folder", "записи больше нет в папке"))
            }
        }
        var description: String { text.raw }
        var described: String { text.loc }
    }
    static func obstacleToTranscribing(_ dir: URL, meta: [String: Any]? = nil) -> Obstacle? {
        guard let meta = meta ?? SessionState.read(dir) else { return .unreadable }
        let survives = (meta["files"] as? [String: String])?.values.contains { hasFile(dir, $0) } == true
        return survives ? nil : (meta["audio_discarded"] as? Bool == true ? .audioDiscarded : .audioGone)
    }

    enum Plan: Equatable { case transcribe(clearingFirst: Bool), finish, refuse(Refusal) }
    enum Refusal: Equatable, CustomStringConvertible {
        case configUnreadable(String), transcriptionOff, cannotTranscribe(Obstacle), retired(String)
        private var text: (raw: String, loc: String) {
            switch self {
            case .configUnreadable(let reason): ("\(Config.Unreadable(reason: reason)). Nothing in this session has been touched; fix the file and run this again.", localised("config.json can't be read (\(reason)), and until it can, transcription and summaries wait. Nothing in this recording has been touched.", "config.json не читается (\(reason)), и пока это так, расшифровка и саммари ждут. В этой записи ничего не тронуто."))
            case .transcriptionOff: ("Transcription is off in the config, so there is nothing to transcribe with — set transcription.enabled back to true.", localised("Transcription is off in the settings, so there is nothing to transcribe with — turn transcription.enabled back on.", "Расшифровка выключена в настройках, расшифровывать нечем — включите transcription.enabled обратно."))
            case .cannotTranscribe(let obstacle): ("This session can't be transcribed: \(obstacle).", localised("This recording can't be transcribed: \(obstacle.described).", "Эту запись не расшифровать: \(obstacle.described)."))
            case .retired(let why): ("This session was retired without a transcript: \(why)\nTranscribe it from its audio anyway with `amanu process --again`.", localised("This recording was retired without a transcript: \(why)\nRe-transcribe makes one from its audio anyway.", "Эту запись оставили без расшифровки: \(why)\nКнопка «Расшифровать заново» всё равно сделает её из звука."))
            }
        }
        var description: String { text.raw }
        var described: String { text.loc }
    }
    static func plan(for item: SessionInventory.Item, again: Bool = false, transcriptionEnabled: Bool = Config.transcriptionEnabled(), configProblem: String? = Config.unreadableReason) -> Plan {
        if let configProblem { return .refuse(.configUnreadable(configProblem)) }
        if item.transcript == .done, !again { return .finish }
        guard transcriptionEnabled else { return .refuse(.transcriptionOff) }
        if let obstacle = obstacleToTranscribing(item.dir) { return .refuse(.cannotTranscribe(obstacle)) }
        if case .failed(let why) = item.transcript, !again { return .refuse(.retired(why)) }
        return .transcribe(clearingFirst: again)
    }
    @discardableResult
    static func markForRetranscription(_ dir: URL) -> Bool {
        do {
            try SessionClaim.acquire(dir, stage: .transcribe)
            defer { SessionClaim.release(dir) }
            try Data(EngineResolver.configuredEngine(for: dir).utf8).write(to: dir.appendingPathComponent(TranscriptVersions.requestFile), options: .atomic)
            try SessionState.amend(dir, with: [SessionState.Key.transcriptionFailed: nil, SessionState.Key.transcriptionAttempts: nil, SessionState.Key.transcriptionDeferred: nil])
            TranscriptionScratch.remove(in: dir, includingDerivedAudio: true)
            appendSessionLog("queued a new transcript version", to: dir)
            return true
        } catch {
            appendSessionLog("couldn't request re-transcription — \(error)", to: dir)
            return false
        }
    }
    static func rename(_ label: String, to name: String?, in dir: URL) {
        let value = (name?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        do {
            try SessionLock.withLock(dir) {
                var names = SpeakerNames.read(from: dir) ?? SpeakerNames()
                names.speakers[label] = SpeakerNames.Entry(name: value, source: .manual)
                try names.write(to: dir)
                if let transcript = readTranscript(dir) { try transcript.writeMarkdown(to: dir, names: names) }
                SessionState.update(dir, with: [SessionState.Key.speakersStatus: nil])
            }
            appendSessionLog(value.map { "\(label) named \"\($0)\" by hand" } ?? "\(label) cleared by hand", to: dir)
        } catch {
            appendSessionLog("couldn't save the name for \(label): \(error)", to: dir)
        }
    }
}
