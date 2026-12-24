import Foundation
import Testing

@testable import amanu

@Suite("SessionSearch")
struct SessionSearchTests {
    private static func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-search-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @discardableResult
    private static func session(
        _ name: String,
        in root: URL,
        title: String? = nil,
        started: String = "2026-09-28T09:00:00Z",
        duration: Int = 600,
        summary: String? = nil,
        speakers: [String: String] = [:],
        segments: [Transcript.Segment]? = nil,
        markdownTranscript: String? = nil
    ) throws -> URL {
        let dir = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var meta: [String: Any] = ["started": started, "duration_seconds": duration]
        if let title { meta["title"] = title }
        try JSONSerialization.data(withJSONObject: meta)
            .write(to: dir.appendingPathComponent("meta.json"))
        if let summary {
            try Data(summary.utf8).write(to: dir.appendingPathComponent("summary.md"))
        }
        if !speakers.isEmpty {
            let entries = Dictionary(uniqueKeysWithValues: speakers.map {
                ($0.key, SpeakerNames.Entry(name: $0.value, source: .manual))
            })
            try SpeakerNames(speakers: entries).write(to: dir)
        }
        if let segments {
            try JSONEncoder().encode(Transcript(
                engine: "parakeet", model: "v3", created_at: started, segments: segments
            )).write(to: dir.appendingPathComponent("transcript.json"))
        }
        if let markdownTranscript {
            try Data(markdownTranscript.utf8)
                .write(to: dir.appendingPathComponent("transcript.md"))
        }
        return dir
    }

    @Test("Matches across title, folder name, speaker names, summary, and transcript with Russian diacritics")
    func searchesAcrossAllArtifacts() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }

        let roadmap = try Self.session(
            "2026-09-28-100000-roadmap", in: root,
            title: "Q4 Pricing Review",
            summary: "## Decisions\nWe agreed on the enterprise migration schedule.",
            speakers: ["me": "Samat", "them": "Фёдор"],
            segments: [
                .init(speaker: "me", start_ms: 5_000, end_ms: 9_000, text: "Let's check the rollout plan."),
                .init(speaker: "them", start_ms: 75_000, end_ms: 82_000, text: "Ещё нужно обновить тарифы до пятницы."),
            ]
        )
        try Self.session(
            "2026-09-27-100000-standup", in: root,
            title: "Daily Standup",
            summary: "Quick status check.",
            segments: [
                .init(speaker: "me", start_ms: 1_000, end_ms: 3_000, text: "All green on CI.")
            ]
        )

        // Multi-word query spanning speaker name (with е/ё folding) and transcript.
        let crossField = SessionSearch.search(
            root: root,
            query: .init(text: "федор тарифы")
        )
        #expect(crossField.count == 1)
        #expect(crossField[0].item.name == roadmap.lastPathComponent)
        #expect(crossField[0].hits.contains { $0.field == .speaker && $0.speaker == "Фёдор" })
        #expect(crossField[0].hits.contains {
            $0.field == .transcript && $0.speaker == "Фёдор" && $0.timestampMs == 75_000
        })

        // Folder name / date prefix matches even when a separate title is set.
        let byDateFolder = SessionSearch.search(
            root: root,
            query: .init(text: "2026-09-28")
        )
        #expect(byDateFolder.map(\.item.name) == [roadmap.lastPathComponent])

        // Summary-only scope ignores title and transcript matches.
        let summaryOnly = SessionSearch.search(
            root: root,
            query: .init(text: "rollout", scope: .summary)
        )
        #expect(summaryOnly.isEmpty)

        let summaryHit = SessionSearch.search(
            root: root,
            query: .init(text: "migration", scope: .summary)
        )
        #expect(summaryHit.count == 1)
        #expect(summaryHit[0].hits.first?.field == .summary)
    }

    @Test("Speaker filter narrows sessions and scopes transcript hits to that speaker")
    func filtersBySpeaker() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }

        try Self.session(
            "2026-09-28-100000-sync", in: root,
            title: "Weekly Sync",
            speakers: ["me": "Samat", "them": "Alex"],
            segments: [
                .init(speaker: "me", start_ms: 1_000, end_ms: 4_000, text: "Samat mentioned the budget."),
                .init(speaker: "them", start_ms: 12_000, end_ms: 18_000, text: "Alex confirmed the deadline."),
            ]
        )

        let alexBudget = SessionSearch.search(
            root: root,
            query: .init(text: "budget", scope: .transcript, speaker: "Alex")
        )
        #expect(alexBudget.isEmpty)

        let alexDeadline = SessionSearch.search(
            root: root,
            query: .init(text: "deadline", scope: .transcript, speaker: "alex")
        )
        #expect(alexDeadline.count == 1)
        #expect(alexDeadline[0].hits.count == 1)
        #expect(alexDeadline[0].hits[0].speaker == "Alex")
        #expect(alexDeadline[0].hits[0].timestampMs == 12_000)

        let speakerOnly = SessionSearch.search(
            root: root,
            query: .init(text: "", speaker: "Alex")
        )
        #expect(speakerOnly.count == 1)
    }

    @Test("Date window parsing and --since filtering exclude older sessions")
    func filtersBySince() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }

        let recent = try Self.session(
            "2026-09-28-100000-recent", in: root,
            title: "Architecture",
            started: "2026-09-28T10:00:00Z"
        )
        try Self.session(
            "2026-09-01-100000-old", in: root,
            title: "Architecture",
            started: "2026-09-01T10:00:00Z"
        )

        let now = try #require(ISO8601DateFormatter().date(from: "2026-09-30T12:00:00Z"))
        let since = try #require(SessionSearch.parseSince("7d", now: now))
        let matches = SessionSearch.search(
            root: root,
            query: .init(text: "architecture", since: since)
        )
        #expect(matches.map(\.item.name) == [recent.lastPathComponent])
        #expect(SessionSearch.parseSince("2mo", now: now) != nil)
        #expect(SessionSearch.parseSince("2026-09-20") != nil)
        #expect(SessionSearch.parseSince("not-a-date") == nil)
    }

    @Test("Falls back to transcript.md, honours cancellation, and encodes JSON cleanly")
    func markdownFallbackCancellationAndJSON() throws {
        let root = try Self.folder()
        defer { try? FileManager.default.removeItem(at: root) }

        try Self.session(
            "2026-09-28-100000-imported", in: root,
            title: "Imported Call",
            markdownTranscript: "We discussed the webhook retry policy in detail."
        )

        let cancelled = SessionSearch.search(
            root: root,
            query: .init(text: "webhook"),
            isCancelled: { true }
        )
        #expect(cancelled.isEmpty)

        // Zero maxHits skips excerpt building while still returning matching items.
        let listOnly = SessionSearch.search(
            root: root,
            query: .init(text: "imported", maxHitsPerSession: 0)
        )
        #expect(listOnly.count == 1)
        #expect(listOnly[0].hits.isEmpty)

        let matches = SessionSearch.search(root: root, query: .init(text: "webhook"))
        #expect(matches.count == 1)
        #expect(matches[0].hits.first?.field == .transcript)
        #expect(SessionSearch.formatTimestamp(3_725_000) == "1:02:05")
        #expect(SessionSearch.formatTimestamp(75_000) == "01:15")

        let json = try SessionSearch.encodeJSON(matches)
        let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        #expect(parsed?.count == 1)
        #expect(parsed?[0]["title"] as? String == "Imported Call")
        let formatted = SearchSessions.formatMatch(matches[0])
        #expect(formatted.contains("Imported Call"))
        #expect(formatted.contains("[transcript]"))
    }
}
