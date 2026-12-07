import Foundation

struct TranscriptSegment: Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    let speaker: String?

    init(start: TimeInterval, end: TimeInterval, text: String, speaker: String? = nil) {
        self.start = start
        self.end = end
        self.text = text
        self.speaker = speaker
    }
}

enum TranscriptionInput: Sendable {
    case perTrack, multichannel, mixed

    var metadataName: String {
        switch self {
        case .perTrack: "per-track"
        case .multichannel: "multichannel"
        case .mixed: "mixed"
        }
    }
}

enum MultichannelSpeakerLabels {
    static func map(_ segments: [TranscriptSegment]) -> [Transcript.Segment] {
        segments.map { Transcript.Segment(speaker: sideLabel($0.speaker), start_ms: Int($0.start * 1000), end_ms: Int($0.end * 1000), text: $0.text) }
    }

    static func collapseSingleSides(_ segments: [Transcript.Segment]) -> [Transcript.Segment] {
        let labels = ["me", "them"].reduce(into: [String: Set<String>]()) { out, side in
            out[side] = Set(segments.map(\.speaker).filter { $0 == side || $0.hasPrefix("\(side) ") })
        }
        return segments.map { segment in
            let side = ["me", "them"].first { segment.speaker == $0 || segment.speaker.hasPrefix("\($0) ") }
            guard let side, labels[side]?.count == 1 else { return segment }
            return Transcript.Segment(speaker: side, start_ms: segment.start_ms, end_ms: segment.end_ms, text: segment.text)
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

protocol TranscriptionFailure: Error {
    var isPermanent: Bool { get }
    var isEnvironmental: Bool { get }
}

extension TranscriptionFailure {
    var isEnvironmental: Bool { false }
}

protocol TranscriptionEngine: Sendable {
    var name: String { get }
    var model: String { get }
    var input: TranscriptionInput { get }
    func prepare() async throws
    func transcribe(_ audio: URL) async throws -> [TranscriptSegment]
    func release() async
}
