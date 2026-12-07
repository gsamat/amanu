import Foundation

enum Summarizer {
    private static let maxCharsPerCall = 60_000
    @discardableResult
    static func summarize(transcript: Transcript, context: [String], into dir: URL) async -> String? {
        func log(_ message: String) { appendSessionLog(message, to: dir) }
        if let reason = Config.unreadableReason {
            log("summary waits — config.json can't be read (\(reason))")
            return nil
        }
        let settings = Config.summary()
        guard MeetingEgress.route(for: .summary) != nil else { return nil }
        let body = transcript.segments.map { "\($0.speaker): \($0.text)" }.joined(separator: "\n")
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            log("summary skipped — the transcript is empty")
            return nil
        }
        let backends = MeetingEgress.backends(for: .summary)
        guard !backends.isEmpty else {
            log("summary skipped — no backend available")
            Analytics.track(.summaryFailed, [.backend: .text(settings.backend), .reason: .text(Analytics.Reason.noKey.rawValue), .outcome: .text(Analytics.Outcome.deferred.rawValue)])
            return nil
        }
        var attempt = ChainAttempt(), lastReason = Analytics.Reason.unknown
        let header = context.isEmpty ? "" : context.joined(separator: "\n") + "\n"
        for backend in backends {
            do {
                log("summarizing with \(backend.name)")
                let text = try await produce(body: body, header: header, settings: settings, backend: backend).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw LLMError.emptyResponse(backend.name) }
                try Data((text + "\n").utf8).write(to: dir.appendingPathComponent("summary.md"), options: .atomic)
                log("summary written by \(backend.name)")
                SessionState.update(dir, with: [SessionState.Key.summaryStatus: nil, SessionState.Key.summaryFailedFor: nil, SessionState.Key.summaryDeferrals: nil, SessionState.Key.summaryStale: nil])
                Analytics.track(.summaryFinished, [.backend: .text(backend.name), .model: .text(AnalyticsCatalogue.summaryModel(backend: backend.name, model: backend.model))])
                return backend.name
            } catch {
                attempt.note(error, from: backend)
                lastReason = Analytics.reason(for: error)
                Analytics.track(.summaryBackendFailed, [.backend: .text(backend.name), .model: .text(AnalyticsCatalogue.summaryModel(backend: backend.name, model: backend.model)), .reason: .text(lastReason.rawValue)])
                log(LLMError.isUsageLimit(error)
                    ? "\(backend.name) is out of allowance — trying the next backend"
                    : LLMError.isSignedOut(error)
                    ? "\(backend.name) is signed out — sign it back in; trying the next backend"
                    : "summary via \(backend.name) failed: \(error)")
            }
        }
        let previous = SessionState.value(dir, SessionState.Key.summaryDeferrals) as? Int ?? 0
        let verdict = attempt.verdict(after: previous)
        SessionState.update(dir, with: ChainAttempt.fields(for: verdict, previous: previous, statusKey: SessionState.Key.summaryStatus, fingerprintKey: SessionState.Key.summaryFailedFor, countKey: SessionState.Key.summaryDeferrals, fingerprint: MeetingEgress.fingerprint(for: .summary)))
        let (deferred, note): (Bool, String) = switch verdict {
        case .deferred: (true, "no backend answered, and at least one could not be reached — summary deferred, will be retried later")
        case .gaveUp(let deferrals?): (false, "no backend has answered in \(deferrals) tries — giving up on the summary until the summary settings, keys or backends change")
        case .gaveUp(nil): (false, "every backend failed for good — giving up on the summary until the summary settings, keys or backends change")
        }
        log(note)
        Analytics.track(.summaryFailed, [.backend: .text(settings.backend), .reason: .text(lastReason.rawValue), .outcome: .text((deferred ? Analytics.Outcome.deferred : .gaveUp).rawValue)])
        return nil
    }
    private static func produce(body: String, header: String, settings: Config.SummarySettings, backend: LLMBackend) async throws -> String {
        let target = settings.language.map { "Write the note in \($0)." } ?? "Write the note in the same language the meeting was held in."
        let system = "You are taking notes on a meeting from its transcript.\n\(target) Translate the section headings into that language too.\nInvent nothing that isn't in the transcript. If something never came up, say so.\nThe transcript is machine-made and contains recognition errors — read past odd words rather than treating them as meaningful.\nSpeakers are labelled \"me\" (the person recording) and \"them\" (everyone else)."
        let limit = min(maxCharsPerCall, backend.promptLimit ?? maxCharsPerCall)
        if body.count <= limit { return try await backend.call(system, singlePassPrompt(body: body, header: header, template: settings.template)) }
        let chunks = split(body, limit: limit)
        let chunkInstructions = "Below is one part of a long meeting transcript. Write a compact set of notes on it:\nwhat was discussed, what was decided, which tasks and questions came up.\nFacts from this part only, no preamble."
        var notes: [String] = []
        for (index, chunk) in chunks.enumerated() {
            notes.append(try await backend.call(system, "\(header)Part \(index + 1) of \(chunks.count).\n\(chunkInstructions)\n\n---\n\(chunk)"))
        }
        return try await backend.call(system, "\(header)\nBelow are consecutive notes on parts of a single meeting. Combine them into one note.\n\(settings.template)\n\n---\n" + notes.joined(separator: "\n\n---\n\n"))
    }
    static func singlePassPrompt(body: String, header: String, template: String) -> String { "\(header)\n\(template)\n\n---\n\(body)" }
    private static func split(_ text: String, limit: Int) -> [String] {
        var chunks: [String] = [], current: [String] = [], size = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if size + line.count > limit && !current.isEmpty {
                chunks.append(current.joined(separator: "\n"))
                (current, size) = ([], 0)
            }
            current.append(String(line))
            size += line.count + 1
        }
        if !current.isEmpty { chunks.append(current.joined(separator: "\n")) }
        return chunks
    }
}
