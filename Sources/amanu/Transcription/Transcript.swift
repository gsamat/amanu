import Foundation

struct Transcript: Codable {
    struct Segment: Codable {
        let speaker: String
        let start_ms: Int
        let end_ms: Int
        let text: String
    }

    let engine: String
    let model: String
    let created_at: String
    let segments: [Segment]

    func write(to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let json = try encoder.encode(self)
        try writeMarkdown(to: dir, names: SpeakerNames.read(from: dir))
        try json.write(to: dir.appendingPathComponent("transcript.json"), options: .atomic)
    }

    func writeMarkdown(to dir: URL, names: SpeakerNames?) throws {
        let title = SessionState.value(dir, "transcript_session_name") as? String ?? dir.lastPathComponent
        try Data(rendered(title: title, names: names).utf8).write(to: dir.appendingPathComponent("transcript.md"), options: .atomic)
    }

    func named(with names: SpeakerNames?) -> Transcript {
        guard let names else { return self }
        return Transcript(
            engine: engine, model: model, created_at: created_at,
            segments: segments.map { Segment(speaker: names.name(for: $0.speaker), start_ms: $0.start_ms, end_ms: $0.end_ms, text: $0.text) })
    }

    func rendered(title: String, names: SpeakerNames?) -> String {
        var lines = ["# \(title)", "", "engine: \(engine) (\(model))"]
        let named = (names?.speakers ?? [:]).compactMap { label, entry in entry.name.map { "\(label) → \($0)" } }.sorted()
        if !named.isEmpty { lines.append("speakers: " + named.joined(separator: ", ")) }
        lines.append("")
        let entries: [(startMs: Int, speaker: String, text: String)] = Self.formatsTurns(engine)
            ? paragraphs(names: names).map { ($0.start_ms, $0.speaker, $0.text) }
            : segments.map { ($0.start_ms, names?.name(for: $0.speaker) ?? $0.speaker, $0.text) }
        lines += entries.flatMap { ["**[\(Self.clock($0.startMs))] \($0.speaker):** \($0.text)", ""] }
        return lines.joined(separator: "\n")
    }

    static func formatsTurns(_ engine: String) -> Bool {
        engine == "assemblyai" || engine == "elevenlabs"
    }

    private func paragraphs(names: SpeakerNames?) -> [Paragraph] {
        var result: [Paragraph] = []
        var lastBySpeaker: [String: Int] = [:]
        for segment in segments {
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let speaker = names?.name(for: segment.speaker) ?? segment.speaker
            if let index = lastBySpeaker[speaker], segment.start_ms - result[index].end_ms <= 1_500 {
                let separator = text.first.map { ",.!?;:…)]}»".contains($0) } == true ? "" : " "
                result[index].text += separator + text
                result[index].end_ms = max(result[index].end_ms, segment.end_ms)
            } else {
                lastBySpeaker[speaker] = result.count
                result.append(Paragraph(speaker: speaker, start_ms: segment.start_ms, end_ms: segment.end_ms, text: text))
            }
        }
        return result
    }

    private struct Paragraph {
        let speaker: String
        let start_ms: Int
        var end_ms: Int
        var text: String
    }

    private static func clock(_ ms: Int) -> String {
        let total = ms / 1000
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
