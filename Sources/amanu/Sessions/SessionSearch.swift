import Foundation

/// Full-text search across the recordings folder, read straight from disk.
///
/// Like `SessionInventory`, this deliberately keeps no sidecar index. Meeting
/// folders are ordinary directories that a person edits, renames, or deletes in
/// Finder, and reading directly from disk guarantees results never go stale.
enum SessionSearch {
    enum Field: String, CaseIterable, Sendable, Codable {
        case title
        case speaker
        case summary
        case transcript
    }

    enum Scope: String, CaseIterable, Sendable {
        case all
        case summary
        case transcript
    }

    struct Hit: Equatable, Sendable, Codable {
        let field: Field
        let speaker: String?
        let timestampMs: Int?
        let snippet: String

        enum CodingKeys: String, CodingKey {
            case field
            case speaker
            case timestampMs = "timestamp_ms"
            case snippet
        }
    }

    struct Match: Sendable {
        let item: SessionInventory.Item
        let hits: [Hit]
    }

    struct Query: Sendable {
        var text: String = ""
        var scope: Scope = .all
        var speaker: String?
        var since: Date?
        /// Maximum excerpts collected per session. Passing `0` skips excerpt
        /// extraction and avoids reading `transcript.json` when lighter fields
        /// already satisfy the query (used for live filtering in the window).
        var maxHitsPerSession: Int = 3

        var terms: [String] { SessionSearch.terms(in: text) }
        var isEmpty: Bool { terms.isEmpty && trimmedSpeaker == nil && since == nil }

        var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        var trimmedSpeaker: String? {
            guard let speaker else { return nil }
            let trimmed = speaker.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    struct JSONMatch: Encodable, Sendable {
        let folder: String
        let name: String
        let title: String?
        let started: String?
        let durationSeconds: Int?
        let hits: [Hit]

        enum CodingKeys: String, CodingKey {
            case folder
            case name
            case title
            case started
            case durationSeconds = "duration_seconds"
            case hits
        }
    }

    private static let compareOptions: String.CompareOptions = [
        .caseInsensitive, .diacriticInsensitive,
    ]

    static func terms(in query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Search an already-scanned list of sessions, preserving their order and
    /// checking `isCancelled` between sessions so rapid typing cancels stale work.
    static func search(
        items: [SessionInventory.Item],
        query: Query,
        isCancelled: () -> Bool = { false }
    ) -> [Match] {
        guard !query.isEmpty else { return [] }
        var matches: [Match] = []
        for item in items {
            if isCancelled() { return [] }
            if let found = match(item: item, query: query) {
                matches.append(found)
            }
        }
        return matches
    }

    /// Convenience for scanning a recordings root and searching it in one pass.
    static func search(
        root: URL,
        query: Query,
        isCancelled: () -> Bool = { false }
    ) -> [Match] {
        search(items: SessionInventory.scan(root: root), query: query, isCancelled: isCancelled)
    }

    /// Encode matches as stable, human-readable JSON for `amanu search --json`.
    static func encodeJSON(_ matches: [Match]) throws -> String {
        let iso = ISO8601DateFormatter()
        let payload = matches.map { match in
            JSONMatch(
                folder: match.item.dir.path,
                name: match.item.name,
                title: match.item.title,
                started: match.item.started.map { iso.string(from: $0) },
                durationSeconds: match.item.duration.map { Int($0.rounded()) },
                hits: match.hits
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        return String(decoding: data, as: UTF8.self)
    }

    /// Parse `--since`: a relative window (`24h`, `7d`, `2w`, `1m`, `1mo`),
    /// a calendar date (`YYYY-MM-DD`), or an ISO-8601 timestamp.
    static func parseSince(_ raw: String, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        let lowered = value.lowercased()
        if lowered.hasSuffix("mo"), let amount = Int(lowered.dropLast(2)), amount > 0 {
            return calendar.date(byAdding: .month, value: -amount, to: now)
        }
        if let unit = lowered.last, let amount = Int(lowered.dropLast()), amount > 0 {
            switch unit {
            case "h": return calendar.date(byAdding: .hour, value: -amount, to: now)
            case "d": return calendar.date(byAdding: .day, value: -amount, to: now)
            case "w": return calendar.date(byAdding: .day, value: -(amount * 7), to: now)
            case "m": return calendar.date(byAdding: .month, value: -amount, to: now)
            default: break
            }
        }

        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = calendar.timeZone
        day.dateFormat = "yyyy-MM-dd"
        if let date = day.date(from: value) { return date }

        return ISO8601DateFormatter().date(from: value)
    }

    /// Format a millisecond offset from the start of a recording for CLI output.
    static func formatTimestamp(_ ms: Int) -> String {
        let totalSeconds = max(0, ms / 1000)
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    /// Ranges in `text` matching any query term, used by the recordings window
    /// to highlight hits inside the rendered summary and transcript previews.
    static func matchRanges(in text: String, query: String) -> [NSRange] {
        let queryTerms = terms(in: query)
        guard !queryTerms.isEmpty, !text.isEmpty else { return [] }
        var ranges: [NSRange] = []
        for term in queryTerms {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let found = text.range(
                      of: term, options: compareOptions, range: searchStart..<text.endIndex)
            {
                ranges.append(NSRange(found, in: text))
                searchStart = found.upperBound
            }
        }
        return ranges.sorted { lhs, rhs in
            lhs.location != rhs.location ? lhs.location < rhs.location : lhs.length > rhs.length
        }
    }

    // MARK: - per-session matching

    private static func match(item: SessionInventory.Item, query: Query) -> Match? {
        if let since = query.since {
            guard let started = item.started, started >= since else { return nil }
        }

        let dir = item.dir
        let names = SpeakerNames.read(from: dir)
        let terms = query.terms
        let collectHits = query.maxHitsPerSession > 0

        // Fast path for speaker-free queries: check title, folder name, saved
        // speaker names, and summary.md before reading and decoding the much
        // larger transcript.json.
        let summaryText = query.scope == .transcript
            ? nil
            : (try? String(contentsOf: dir.appendingPathComponent("summary.md"), encoding: .utf8))

        let title = item.title ?? item.name
        var matchedTerms = Set<String>()
        func markTerms(in candidate: String) {
            for term in terms where !matchedTerms.contains(term) {
                if candidate.range(of: term, options: compareOptions) != nil {
                    matchedTerms.insert(term)
                }
            }
        }

        if query.trimmedSpeaker == nil, !terms.isEmpty {
            if query.scope == .all {
                markTerms(in: title)
                if item.title != nil { markTerms(in: item.name) }
                for speaker in resolvedSpeakerNames(names: names) { markTerms(in: speaker) }
            }
            if let summaryText { markTerms(in: summaryText) }
            if !collectHits, matchedTerms.count == terms.count {
                return Match(item: item, hits: [])
            }
        }

        let needsTranscript = query.scope != .summary
            && (query.trimmedSpeaker != nil
                || matchedTerms.count < terms.count
                || collectHits)
        let transcript = needsTranscript ? PostProcessor.readTranscript(dir) : nil

        let matchedSpeakerLabels = matchingSpeakerLabels(
            filter: query.trimmedSpeaker, names: names, transcript: transcript)
        if query.trimmedSpeaker != nil && matchedSpeakerLabels.isEmpty {
            return nil
        }

        if terms.isEmpty {
            var hits: [Hit] = []
            if collectHits, let speakerFilter = query.trimmedSpeaker {
                let display = resolvedSpeakerNames(
                    labels: matchedSpeakerLabels, names: names
                ).first ?? speakerFilter
                hits.append(Hit(field: .speaker, speaker: display, timestampMs: nil, snippet: display))
            }
            return Match(item: item, hits: hits)
        }

        let allSpeakerNames = resolvedSpeakerNames(names: names, transcript: transcript)
        if query.scope == .all {
            markTerms(in: title)
            if item.title != nil { markTerms(in: item.name) }
            for speaker in allSpeakerNames { markTerms(in: speaker) }
        }
        if let summaryText { markTerms(in: summaryText) }

        let fallbackMarkdown = (query.scope != .summary && transcript == nil)
            ? (try? String(contentsOf: dir.appendingPathComponent("transcript.md"), encoding: .utf8))
            : nil

        if let transcript {
            for segment in transcript.segments {
                if !matchedSpeakerLabels.isEmpty && !matchedSpeakerLabels.contains(segment.speaker) {
                    continue
                }
                markTerms(in: segment.text)
                if matchedTerms.count == terms.count { break }
            }
        } else if let fallbackMarkdown {
            markTerms(in: fallbackMarkdown)
        }

        guard matchedTerms.count == terms.count else { return nil }
        guard collectHits else { return Match(item: item, hits: []) }

        let limit = query.maxHitsPerSession
        let needles = terms.count > 1 ? [query.trimmedText] + terms : terms
        var hits: [Hit] = []

        if query.scope == .all {
            if let range = firstRange(of: needles, in: title) {
                hits.append(Hit(
                    field: .title, speaker: nil, timestampMs: nil,
                    snippet: excerpt(from: title, around: range)))
            } else if item.title != nil, let range = firstRange(of: needles, in: item.name) {
                hits.append(Hit(
                    field: .title, speaker: nil, timestampMs: nil,
                    snippet: excerpt(from: item.name, around: range)))
            }
        }

        if query.scope == .all && hits.count < limit {
            for speaker in allSpeakerNames where hits.count < limit {
                if firstRange(of: needles, in: speaker) != nil {
                    hits.append(Hit(field: .speaker, speaker: speaker, timestampMs: nil, snippet: speaker))
                }
            }
        }

        if let summaryText, hits.count < limit {
            for range in distinctRanges(of: needles, in: summaryText, limit: limit - hits.count) {
                hits.append(Hit(
                    field: .summary, speaker: nil, timestampMs: nil,
                    snippet: excerpt(from: summaryText, around: range)))
            }
        }

        if let transcript, hits.count < limit {
            for segment in transcript.segments where hits.count < limit {
                if !matchedSpeakerLabels.isEmpty && !matchedSpeakerLabels.contains(segment.speaker) {
                    continue
                }
                if let range = firstRange(of: needles, in: segment.text) {
                    let speaker = displaySpeaker(segment.speaker, names: names)
                    hits.append(Hit(
                        field: .transcript, speaker: speaker, timestampMs: segment.start_ms,
                        snippet: excerpt(from: segment.text, around: range)))
                }
            }
        } else if let fallbackMarkdown, hits.count < limit {
            for range in distinctRanges(of: needles, in: fallbackMarkdown, limit: limit - hits.count) {
                hits.append(Hit(
                    field: .transcript, speaker: nil, timestampMs: nil,
                    snippet: excerpt(from: fallbackMarkdown, around: range)))
            }
        }

        return Match(item: item, hits: hits)
    }

    private static func matchingSpeakerLabels(
        filter: String?,
        names: SpeakerNames?,
        transcript: Transcript?
    ) -> Set<String> {
        guard let filter else { return [] }
        var labels = Set<String>()
        if let speakers = names?.speakers {
            for (label, entry) in speakers {
                let candidates = [label, entry.name, SpeakerNames.described(label: label)]
                    .compactMap { $0 }
                if candidates.contains(where: { $0.range(of: filter, options: compareOptions) != nil }) {
                    labels.insert(label)
                }
            }
        }
        if let transcript {
            for label in SpeakerNamer.orderedLabels(of: transcript) {
                let candidates = [label, names?.speakers[label]?.name, SpeakerNames.described(label: label)]
                    .compactMap { $0 }
                if candidates.contains(where: { $0.range(of: filter, options: compareOptions) != nil }) {
                    labels.insert(label)
                }
            }
        }
        return labels
    }

    private static func resolvedSpeakerNames(
        labels: Set<String>? = nil,
        names: SpeakerNames?,
        transcript: Transcript? = nil
    ) -> [String] {
        var ordered: [String] = []
        var seen = Set<String>()
        func add(_ value: String?) {
            guard let value, !value.isEmpty, seen.insert(value).inserted else { return }
            ordered.append(value)
        }
        if let labels {
            for label in labels.sorted() {
                add(displaySpeaker(label, names: names))
            }
            return ordered
        }
        if let transcript {
            for label in SpeakerNamer.orderedLabels(of: transcript) {
                add(displaySpeaker(label, names: names))
            }
        }
        if let speakers = names?.speakers {
            for label in speakers.keys.sorted() {
                add(displaySpeaker(label, names: names))
            }
        }
        return ordered
    }

    private static func displaySpeaker(_ label: String, names: SpeakerNames?) -> String {
        if let named = names?.speakers[label]?.name, !named.isEmpty { return named }
        return SpeakerNames.described(label: label)
    }

    private static func firstRange(of needles: [String], in text: String) -> Range<String.Index>? {
        for needle in needles {
            if let range = text.range(of: needle, options: compareOptions) {
                return range
            }
        }
        return nil
    }

    /// Find up to `limit` non-overlapping matches spread across different lines
    /// of a Markdown artifact so one repeated word does not fill every slot.
    private static func distinctRanges(
        of needles: [String],
        in text: String,
        limit: Int
    ) -> [Range<String.Index>] {
        guard limit > 0 else { return [] }
        var results: [Range<String.Index>] = []
        var cursor = text.startIndex
        while results.count < limit && cursor < text.endIndex {
            var earliest: Range<String.Index>?
            for needle in needles {
                if let range = text.range(
                    of: needle, options: compareOptions, range: cursor..<text.endIndex)
                {
                    if earliest == nil || range.lowerBound < earliest!.lowerBound {
                        earliest = range
                    }
                }
            }
            guard let found = earliest else { break }
            results.append(found)
            if let newline = text[found.upperBound...].firstIndex(of: "\n") {
                cursor = text.index(after: newline)
            } else {
                break
            }
        }
        return results
    }

    /// Extract a single-line excerpt centered around `range`, capped to ~140
    /// characters so both terminal output and UI rows stay scannable.
    static func excerpt(from text: String, around range: Range<String.Index>, maxLength: Int = 140) -> String {
        let half = maxLength / 2
        var start = text.index(range.lowerBound, offsetBy: -half, limitedBy: text.startIndex) ?? text.startIndex
        var end = text.index(range.upperBound, offsetBy: half, limitedBy: text.endIndex) ?? text.endIndex

        if start > text.startIndex,
           let space = text[start..<range.lowerBound].firstIndex(where: \.isWhitespace)
        {
            start = text.index(after: space)
        }
        if end < text.endIndex,
           let space = text[range.upperBound..<end].lastIndex(where: \.isWhitespace)
        {
            end = space
        }

        let collapsed = text[start..<end]
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        let prefix = start > text.startIndex ? "…" : ""
        let suffix = end < text.endIndex ? "…" : ""
        return prefix + collapsed + suffix
    }
}
