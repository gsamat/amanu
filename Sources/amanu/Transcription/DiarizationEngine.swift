import CoreML
// FluidAudio ships `OfflineDiarizerManager` as a plain class with no `Sendable`
// annotation, and its `process` is nonisolated. This actor owns the manager
// exclusively and serializes calls through `isProcessing`.
@preconcurrency import FluidAudio
import Foundation

/// Local speaker diarization of the far side, via FluidAudio's offline VBx
/// pipeline — pyannote-style powerset segmentation, WeSpeaker embeddings, and
/// PLDA/VBx clustering, run on the Neural Engine.
actor DiarizationEngine {
    /// Clustering threshold tuned on real multi-person calls (0.8 reduces
    /// over-splitting single speakers compared to FluidAudio's default 0.6).
    static let clusterThreshold: Double = 0.8

    private final class ManagerBox: @unchecked Sendable {
        let value: OfflineDiarizerManager
        init(_ value: OfflineDiarizerManager) { self.value = value }
    }

    private var manager: ManagerBox?
    private var isProcessing = false

    nonisolated let model = "speaker-diarization-coreml (offline VBx)"

    static func modelsDirectory() -> URL {
        OfflineDiarizerModels.defaultModelsDirectory()
            .appendingPathComponent(Repo.diarizer.folderName, isDirectory: true)
    }

    static func missingModels() -> [String] {
        let directory = modelsDirectory()
        return ModelNames.OfflineDiarizer.requiredModels
            .filter {
                !FileManager.default.fileExists(
                    atPath: directory.appendingPathComponent($0).path)
            }
            .sorted()
    }

    func prepare() async throws {
        guard manager == nil else { return }
        var config = OfflineDiarizerConfig.default
        config.clustering.threshold = Self.clusterThreshold
        let created = OfflineDiarizerManager(config: config)
        let configuration = MLModelConfiguration()
        // Keep Core ML on ANE + CPU to avoid FluidAudio GPU graph-compile issues.
        configuration.computeUnits = .cpuAndNeuralEngine
        try await created.prepareModels(configuration: configuration)
        manager = ManagerBox(created)
    }

    /// Who spoke when in `audio`, on the file's own clock. Never throws: a
    /// diarization failure leaves the far side as plain "them" rather than
    /// costing the meeting its transcript.
    func voices(in audio: URL) async -> [DiarizationAlignment.Voice] {
        guard let box = manager, !isProcessing else { return [] }
        isProcessing = true
        defer { isProcessing = false }
        do {
            let result = try await box.value.process(audio)
            return result.segments.map {
                DiarizationAlignment.Voice(
                    id: $0.speakerId,
                    start: TimeInterval($0.startTimeSeconds),
                    end: TimeInterval($0.endTimeSeconds))
            }
        } catch {
            FileHandle.standardError.write(Data(
                ("warning: local diarization of \(audio.lastPathComponent) failed — "
                    + "\(error); the far side stays \"them\"\n").utf8))
            return []
        }
    }

    func release() async {
        manager = nil
    }
}

/// Aligns anonymous voice spans from a diarizer onto ASR segments by maximum
/// time overlap and assigns stable first-appearance labels ("them A", "them B").
enum DiarizationAlignment {
    struct Voice: Equatable, Sendable {
        let id: String
        let start: TimeInterval
        let end: TimeInterval
    }

    static func voice(of segment: TranscriptSegment, among voices: [Voice]) -> String? {
        let sorted = voices.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        return voice(of: segment, inSorted: sorted)
    }

    private static func voice(of segment: TranscriptSegment, inSorted voices: [Voice]) -> String? {
        var best: String?
        var bestOverlap: TimeInterval = 0
        for voice in voices {
            if voice.start >= segment.end { break }
            let overlap = min(segment.end, voice.end) - max(segment.start, voice.start)
            if overlap > bestOverlap {
                bestOverlap = overlap
                best = voice.id
            }
        }
        return best
    }

    static func labels(
        for segments: [TranscriptSegment], voices: [Voice], side: String
    ) -> [String] {
        guard !voices.isEmpty else { return segments.map { _ in side } }
        let sorted = voices.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
        let assigned = segments.map { voice(of: $0, inSorted: sorted) }

        var letters: [String: String] = [:]
        for id in assigned {
            guard let id, letters[id] == nil else { continue }
            letters[id] = SpeakerAttribution.suffix(letters.count)
        }
        guard letters.count > 1 else { return segments.map { _ in side } }

        return assigned.map { id in
            guard let id, let letter = letters[id] else { return side }
            return "\(side) \(letter)"
        }
    }
}
