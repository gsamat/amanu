import Foundation

enum SpeakerNamer {
    static let maxChars = 60_000
    private static let minQuoteWords = 2

    @discardableResult
    static func name(transcript: Transcript, title: String?, attendees: [String], app: String?, into dir: URL) async -> SpeakerNames? {
        func log(_ message: String) { appendSessionLog(message, to: dir) }
        if let reason = Config.unreadableReason {
            log("naming waits — config.json can't be read (\(reason))")
            return nil
        }
        guard Config.speakerNames().enabled else { return nil }
        let labels = orderedLabels(of: transcript)
        guard !labels.isEmpty else {
            log("naming skipped — the transcript has no speakers")
            return nil
        }
        let existing = SpeakerNames.read(from: dir)
        var resolved = SpeakerNames(speakers: [:])
        if labels.contains("me"), let owner = ownerName() { resolved.speakers["me"] = owner }
        let known = Set((existing?.speakers ?? [:]).filter { $0.value.name != nil }.keys).union(resolved.speakers.keys)
        let asking = labels.filter { !known.contains($0) }
        guard !asking.isEmpty else {
            log("naming — every speaker already has a name")
            return finish(resolved, transcript: transcript, dir: dir, log: log)
        }
        guard let route = MeetingEgress.route(for: .speakerNames) else {
            log("naming — no model may read this meeting (summaries are off, or speaker_names.backend is none), so only your own name is applied")
            return finish(resolved, transcript: transcript, dir: dir, log: log)
        }
        let backends = LLMBackend.available(preference: route.preference, anthropicModel: route.anthropicModel)
        if backends.isEmpty { log("naming — \(route.preference) is not available on this Mac") }
        var attempt = ChainAttempt(), lastBackend = route.preference, lastModel: String?, lastReason = Analytics.Reason.unknown
        for backend in backends {
            do {
                log("naming speakers with \(backend.name)")
                let answer = try await backend.call(systemPrompt, prompt(transcript: transcript, labels: asking, title: title, attendees: attendees, app: app, limit: min(maxChars, backend.promptLimit ?? maxChars)))
                let proposals = try parse(answer)
                var fresh = resolved
                (fresh.backend, fresh.model) = (backend.name, backend.model)
                for proposal in proposals where asking.contains(proposal.label) { fresh.speakers[proposal.label] = accept(proposal, in: transcript, log: log) }
                for label in asking where fresh.speakers[label] == nil { fresh.speakers[label] = SpeakerNames.Entry(name: nil, source: .model) }
                let finished = finish(fresh, transcript: transcript, dir: dir, log: log)
                if let finished {
                    log("named \(finished.namedCount) of \(labels.count) speaker(s)")
                    Analytics.track(.speakerNamesFinished, [.backend: .text(backend.name), .model: .text(AnalyticsCatalogue.summaryModel(backend: backend.name, model: backend.model))])
                }
                return finished
            } catch {
                attempt.note(error, from: backend)
                (lastBackend, lastModel, lastReason) = (backend.name, backend.model, Analytics.reason(for: error))
                log(LLMError.isUsageLimit(error) ? "\(backend.name) is out of allowance — trying the next backend" : LLMError.isSignedOut(error) ? "\(backend.name) is signed out — sign it back in; trying the next backend" : "naming via \(backend.name) failed: \(error)")
            }
        }
        let previous = SessionState.value(dir, SessionState.Key.speakersDeferrals) as? Int ?? 0, verdict = attempt.verdict(after: previous)
        SessionState.update(dir, with: ChainAttempt.fields(for: verdict, previous: previous, statusKey: SessionState.Key.speakersStatus, fingerprintKey: SessionState.Key.speakersFailedFor, countKey: SessionState.Key.speakersDeferrals, fingerprint: MeetingEgress.fingerprint(for: .speakerNames)))
        let (outcome, message): (Analytics.Outcome, String) = switch verdict {
        case .deferred: (.deferred, "no backend answered, and at least one could not be reached — naming deferred, will be retried later")
        case .gaveUp(let deferrals?): (.gaveUp, "no backend has answered in \(deferrals) tries — giving up on speaker names until the naming settings, keys or backends change")
        case .gaveUp(nil): (.gaveUp, "every backend failed for good — giving up on speaker names until the naming settings, keys or backends change")
        }
        log(message)
        Analytics.track(.speakerNamesFailed, [.backend: .text(lastBackend), .model: .text(AnalyticsCatalogue.summaryModel(backend: lastBackend, model: lastModel)), .reason: .text(lastReason.rawValue), .outcome: .text(outcome.rawValue)])
        return nil
    }

    private static func finish(_ fresh: SpeakerNames, transcript: Transcript, dir: URL, log: (String) -> Void) -> SpeakerNames? {
        do {
            return try SessionLock.withLock(dir) {
                let merged = SpeakerNames.read(from: dir)?.merged(with: fresh) ?? fresh
                try merged.write(to: dir)
                try transcript.writeMarkdown(to: dir, names: merged)
                SessionState.update(dir, with: [SessionState.Key.speakersStatus: nil, SessionState.Key.speakersFailedFor: nil, SessionState.Key.speakersDeferrals: nil])
                return merged
            }
        } catch {
            log("couldn't write speaker names: \(error)")
            SessionState.update(dir, with: [SessionState.Key.speakersStatus: "failed"])
            return nil
        }
    }

    static func ownerName() -> SpeakerNames.Entry? { Config.userName().map { SpeakerNames.Entry(name: $0, source: .config) } ?? personName(full: NSFullUserName(), login: NSUserName()).map { SpeakerNames.Entry(name: $0, source: .account) } }
    static func personName(full: String, login: String) -> String? {
        let trimmed = full.trimmingCharacters(in: .whitespacesAndNewlines), lower = trimmed.lowercased()
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare(login) != .orderedSame,
              !["macbook", "imac", "mac mini", "mac pro", "iphone", "ipad", "'s", "’s"].contains(where: lower.contains),
              !["user", "administrator", "admin", "owner", "guest", "me", "пользователь", "админ", "гость"].contains(lower) else { return nil }
        let words = trimmed.split(separator: " ")
        return words.count >= 2 && words.allSatisfy({ $0.allSatisfy { $0.isLetter || $0 == "-" || $0 == "." } }) ? trimmed : nil
    }

    struct Proposal: Decodable {
        let label: String, name: String?, confidence: String?, quote: String?, at_ms: Int?
        private enum CodingKeys: String, CodingKey { case label, name, confidence, quote, at_ms }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            label = try c.decode(String.self, forKey: .label)
            name = try? c.decodeIfPresent(String.self, forKey: .name)
            confidence = try? c.decodeIfPresent(String.self, forKey: .confidence)
            quote = try? c.decodeIfPresent(String.self, forKey: .quote)
            let ms: (Double?) -> Int? = { $0.flatMap { $0.isFinite && $0.magnitude < 1e12 ? Int($0) : nil } }
            at_ms = ms(try? c.decodeIfPresent(Double.self, forKey: .at_ms)) ?? ms((try? c.decodeIfPresent(String.self, forKey: .at_ms)).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) })
        }
    }

    static func accept(_ proposal: Proposal, in transcript: Transcript, log: (String) -> Void = { _ in }) -> SpeakerNames.Entry {
        let unnamed = SpeakerNames.Entry(name: nil, source: .model, confidence: proposal.confidence)
        guard let name = proposal.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return unnamed }
        guard proposal.confidence?.lowercased() == "high" else {
            log("\(proposal.label): \"\(name)\" not confident enough (\(proposal.confidence ?? "unstated")) — leaving the label")
            return unnamed
        }
        guard let quote = proposal.quote, quoteAppears(quote, in: transcript) else {
            log("\(proposal.label): \"\(name)\" dropped — its supporting quote isn't in the transcript")
            return unnamed
        }
        return SpeakerNames.Entry(name: name, source: .model, confidence: proposal.confidence, quote: quote, at_ms: proposal.at_ms)
    }

    static func quoteAppears(_ quote: String, in transcript: Transcript) -> Bool {
        let needle = words(quote), haystack = transcript.segments.flatMap { words($0.text) }
        guard needle.count >= minQuoteWords, haystack.count >= needle.count else { return false }
        return (0...(haystack.count - needle.count)).contains { haystack[$0..<($0 + needle.count)].elementsEqual(needle) }
    }
    private static func words(_ text: String) -> [String] { text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" || $0.isWhitespace }.split(whereSeparator: \.isWhitespace).map(String.init) }

    static func parse(_ answer: String) throws -> [Proposal] {
        guard let start = answer.firstIndex(of: "{"), let end = answer.lastIndex(of: "}"), start < end else { throw LLMError.malformedResponse("no JSON object in the answer") }
        struct Answer: Decodable { let speakers: [Proposal] }
        guard let decoded = try? JSONDecoder().decode(Answer.self, from: Data(answer[start...end].utf8)) else { throw LLMError.malformedResponse("couldn't decode the speaker mapping") }
        return decoded.speakers
    }

    private static let systemPrompt = """
    You are identifying who spoke in a meeting transcript.

    The transcript is machine-made: it has recognition errors, and its speaker labels are mechanical — "me" is the person who recorded the meeting, "them" is the far end, and letter suffixes distinguish voices the recognizer told apart. Your job is to work out which real person each label is.

    Evidence is what people say: someone addressed by name, someone introducing themselves, someone referred to in the third person and then answering. The invitee list helps, but do not assume the people present are the people invited, and do not assume they are in any particular order.

    Answer only for labels you were asked about. Say "high" confidence only when the transcript itself shows the answer — if you are reasoning from who was invited rather than from what was said, that is "medium" at best. Leaving a speaker unidentified is a good outcome; guessing is not.
    """
    private static let instructions = """
    Reply with JSON and nothing else, in this shape:

    {"speakers": [
      {"label": "them A", "name": "Фёдор", "confidence": "high",
       "quote": "Фёдор, что там с договором?", "at_ms": 194000}
    ]}

    One entry per label you were asked about. Use null for `name` when you cannot tell. `quote` must be copied word for word from the transcript — it is checked against the text, and an entry whose quote cannot be found is discarded. `at_ms` is the timestamp of the line you quoted.
    """

    static func prompt(transcript: Transcript, labels: [String], title: String?, attendees: [String], app: String?, limit: Int = maxChars) -> String {
        let header = [title.map { "Meeting: \($0)" }, attendees.isEmpty ? nil : "Invited: " + attendees.joined(separator: ", "), app.map { "Recorded from: \($0)" }, "Identify these labels: " + labels.joined(separator: ", ")].compactMap { $0 }.joined(separator: "\n")
        return "\(header)\n\n\(instructions)\n\n---\n\(body(of: transcript, attendees: attendees, limit: limit))"
    }
    static func body(of transcript: Transcript, attendees: [String], limit: Int = maxChars) -> String {
        let lines = transcript.segments.map { "[\($0.start_ms)] \($0.speaker): \($0.text)" }, whole = lines.joined(separator: "\n")
        guard whole.count > limit else { return whole }
        func take<S: Sequence>(_ seq: S, budget: Int, pad: Int = 0) -> [String] where S.Element == String {
            var out: [String] = [], size = 0
            for line in seq {
                if size + line.count + pad > budget { break }
                out.append(line)
                size += line.count + 1
            }
            return out
        }
        let openingChars = limit * 2 / 5, closingChars = limit / 10
        let opening = take(lines, budget: openingChars), closing = take(lines.reversed(), budget: closingChars).reversed()
        let firstNames = attendees.flatMap { $0.split(separator: " ").map(String.init) }.filter { $0.count > 2 }.map { $0.lowercased() }
        let mentions = lines.dropFirst(opening.count).dropLast(closing.count).filter {
            let lower = $0.lowercased()
            return firstNames.contains { lower.contains($0) }
        }
        let kept = take(mentions.prefix(200), budget: limit - openingChars - closingChars - 120, pad: 1)
        let middle = kept.isEmpty ? [] : ["[… middle of the meeting, lines mentioning invitees …]", kept.joined(separator: "\n")]
        return ([opening.joined(separator: "\n")] + middle + ["[… end of the meeting …]", closing.joined(separator: "\n")]).joined(separator: "\n")
    }
    static func orderedLabels(of transcript: Transcript) -> [String] {
        var seen = Set<String>()
        return transcript.segments.compactMap { seen.insert($0.speaker).inserted ? $0.speaker : nil }
    }
}
