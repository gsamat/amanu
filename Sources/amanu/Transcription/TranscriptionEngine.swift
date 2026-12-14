import Foundation

/// One timed span of recognized speech. Times are relative to whatever audio
/// the engine was handed — a single track for `.perTrack` engines, the mixed
/// session file for `.mixed` ones.
struct TranscriptSegment: Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    /// Diarization label from engines that identify speakers themselves
    /// (assemblyai's "A", "B", …). nil for per-track engines — there the track
    /// *is* the speaker, so the coordinator already knows.
    let speaker: String?

    init(start: TimeInterval, end: TimeInterval, text: String, speaker: String? = nil) {
        self.start = start
        self.end = end
        self.text = text
        self.speaker = speaker
    }
}

/// How the coordinator feeds a session's audio to an engine.
enum TranscriptionInput: Sendable {
    /// One call per track. mic → "me", system → "them"; free two-party
    /// diarization with no speaker model involved.
    case perTrack
    /// Aligned stereo: mic on channel 1, system on channel 2. The engine may
    /// send one request or extract and process the channels independently.
    /// It returns channel-qualified speaker labels, so no energy-based
    /// side attribution is needed.
    case multichannel
    /// One call for the whole session against a single mixed-down file. The
    /// engine diarizes; the coordinator maps its labels back onto me/them by
    /// comparing each utterance's energy in the two source tracks.
    case mixed

    var metadataName: String {
        switch self {
        case .perTrack: return "per-track"
        case .multichannel: return "multichannel"
        case .mixed: return "mixed"
        }
    }
}

/// Multichannel diarization labels combine the one-based channel
/// and the voice within it (`1A`, `2B`). Amanu's stable vocabulary keeps those
/// two facts separate: channel 1 is `me`, channel 2 is `them`, and a suffix is
/// useful only while more than one voice survives on that side.
enum MultichannelSpeakerLabels {
    static func map(_ segments: [TranscriptSegment]) -> [Transcript.Segment] {
        segments.map { segment in
            Transcript.Segment(
                speaker: sideLabel(segment.speaker),
                start_ms: Int(segment.start * 1000),
                end_ms: Int(segment.end * 1000),
                text: segment.text)
        }
    }

    /// Map mono diarization output from a single active side (`me` or `them`)
    /// onto Amanu's side vocabulary, preserving remote voice suffixes (`A`, `B`)
    /// so `collapseSingleSides` can later keep distinct remote speakers.
    static func mapSingleSide(_ segments: [TranscriptSegment], side: String) -> [Transcript.Segment] {
        segments.map { segment in
            let trimmed = segment.speaker?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label = trimmed.isEmpty ? side : "\(side) \(trimmed)"
            return Transcript.Segment(
                speaker: label,
                start_ms: Int(segment.start * 1000),
                end_ms: Int(segment.end * 1000),
                text: segment.text)
        }
    }

    /// Finalize side labels after echo filtering:
    /// - The local microphone always collapses to plain `me` (matching local
    ///   diarization, which only separates voices on `them`), so noise bursts
    ///   or acoustic bleed on the mic never invent `me A`, `me B`, `me C` (#48).
    /// - The far side (`them`) drops its suffix only when a single voice
    ///   survives; multiple remote voices stay distinct (`them A`, `them B`).
    static func collapseSingleSides(
        _ segments: [Transcript.Segment]
    ) -> [Transcript.Segment] {
        let remoteLabels = Set(segments.map(\.speaker).filter {
            $0 == "them" || $0.hasPrefix("them ")
        })
        return segments.map { segment in
            if segment.speaker == "me" || segment.speaker.hasPrefix("me ") {
                guard segment.speaker != "me" else { return segment }
                return Transcript.Segment(
                    speaker: "me",
                    start_ms: segment.start_ms,
                    end_ms: segment.end_ms,
                    text: segment.text)
            }
            if (segment.speaker == "them" || segment.speaker.hasPrefix("them ")),
               remoteLabels.count == 1,
               segment.speaker != "them" {
                return Transcript.Segment(
                    speaker: "them",
                    start_ms: segment.start_ms,
                    end_ms: segment.end_ms,
                    text: segment.text)
            }
            return segment
        }
    }

    private static func sideLabel(_ label: String?) -> String {
        guard let label, let channel = label.first else { return "speaker" }
        let side: String
        switch channel {
        case "1": side = "me"
        case "2": side = "them"
        default: return label
        }
        let suffix = label.dropFirst()
        return suffix.isEmpty ? side : "\(side) \(suffix)"
    }
}

/// A failure that retrying cannot fix: audio with no speech in it, a file that
/// isn't audio at all. The distinction matters because the queue is persistent
/// — a session with no transcript is picked up again at every launch, so a
/// permanent failure retried forever means uploading the same recording to a
/// paid API on every restart, which is what amanu did until 2026.08.17.
protocol TranscriptionFailure: Error {
    var isPermanent: Bool { get }
    /// A failure of the machine rather than of the recording: no key, a key
    /// the service refuses, a model that would not download. Retrying the
    /// same session cannot fix it and neither can giving up on it, so it is
    /// not counted against the session's attempts at all.
    var isEnvironmental: Bool { get }
}

extension TranscriptionFailure {
    var isEnvironmental: Bool { false }
}

/// A speech-to-text engine amanu can run. Engines are prepared lazily (model
/// download + load) when the transcription queue has work and released when it
/// drains, so amanu never idles holding gigabytes of model weights.
protocol TranscriptionEngine: Sendable {
    /// Short engine identifier recorded as transcript.json provenance.
    var name: String { get }
    /// Concrete model identifier recorded as transcript.json provenance.
    var model: String { get }
    /// Whether this engine wants each track separately, aligned stereo, or one
    /// mixed file.
    var input: TranscriptionInput { get }
    func prepare() async throws
    func transcribe(_ audio: URL) async throws -> [TranscriptSegment]
    func release() async
}
