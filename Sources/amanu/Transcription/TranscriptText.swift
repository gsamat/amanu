import Foundation

enum TranscriptText {
    enum Format: String, CaseIterable, Sendable {
        case txt, srt, vtt
    }

    static func render(_ transcript: Transcript, as format: Format, names: SpeakerNames? = nil) -> String {
        switch format {
        case .txt: plain(transcript, names: names)
        case .srt, .vtt: subtitles(transcript, as: format, names: names)
        }
    }

    static func plain(_ transcript: Transcript, names: SpeakerNames? = nil) -> String {
        let labelled = hasSeveralSpeakers(transcript)
        let lines = transcript.segments.compactMap { line($0, labelled: labelled, names: names) }
        return lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
    }

    static func subtitles(_ transcript: Transcript, as format: Format = .srt, names: SpeakerNames? = nil) -> String {
        let labelled = hasSeveralSpeakers(transcript)
        let web = format == .vtt
        var out: [String] = web ? ["WEBVTT", ""] : []
        var cue = 0
        for segment in transcript.segments {
            guard let text = line(segment, labelled: labelled, names: names) else { continue }
            cue += 1
            let end = max(segment.end_ms, segment.start_ms + 1)
            out += [String(cue), "\(timecode(segment.start_ms, web: web)) --> \(timecode(end, web: web))", text, ""]
        }
        return out.joined(separator: "\n")
    }

    private static func line(_ segment: Transcript.Segment, labelled: Bool, names: SpeakerNames?) -> String? {
        let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return labelled ? "\(names?.name(for: segment.speaker) ?? segment.speaker): \(text)" : text
    }

    private static func hasSeveralSpeakers(_ transcript: Transcript) -> Bool {
        Set(transcript.segments.map(\.speaker)).count > 1
    }

    private static func timecode(_ ms: Int, web: Bool) -> String {
        let ms = max(0, ms)
        return String(format: web ? "%02d:%02d:%02d.%03d" : "%02d:%02d:%02d,%03d", ms / 3_600_000, (ms / 60_000) % 60, (ms / 1000) % 60, ms % 1000)
    }
}
