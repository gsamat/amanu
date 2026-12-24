import AVFoundation
import Foundation
import Testing
@testable import amanu

struct GigaAMEngineTests {
    @Test("Long-form capable GigaAM receives the whole recording in one run")
    func longFormPassesWholeTrack() async throws {
        let audio = try makeAudio(seconds: 45)
        let store = try fixtureStore()
        let runtime = RecordingGigaAMRuntime(caps: .longForm)
        let engine = GigaAMEngine(modelStore: store, runtime: runtime)

        try await engine.prepare()
        let segments = try await engine.transcribe(audio)

        #expect(engine.name == "gigaam")
        #expect(engine.model == "gigaam-v4-e2e-rnnt-q8_0")
        #expect(engine.input.metadataName == "per-track")
        #expect(await runtime.sampleCounts == [720_000])
        #expect(segments.map(\.start) == [0])
        #expect(segments.map(\.end) == [45])
        #expect(segments.map(\.text) == ["фрагмент"])
    }

    @Test("Bounded GigaAM models still chunk long recordings and offset segment timestamps")
    func boundedModelIsChunkedAndOffset() async throws {
        let audio = try makeAudio(seconds: 45)
        let store = try fixtureStore()
        let runtime = RecordingGigaAMRuntime(caps: .chunked(maxAudioSeconds: 20))
        let engine = GigaAMEngine(
            modelStore: store,
            runtime: runtime,
            chunkDuration: 20)

        try await engine.prepare()
        let segments = try await engine.transcribe(audio)

        #expect(await runtime.sampleCounts == [320_000, 320_000, 80_000])
        #expect(segments.map(\.start) == [0, 20, 40])
        #expect(segments.map(\.end) == [20, 40, 45])
        #expect(segments.map(\.text) == ["фрагмент", "фрагмент", "фрагмент"])
    }

    @Test("Sub-20 ms trailing chunks are skipped instead of failing the track")
    func shortTrailingChunkIsSkipped() async throws {
        // 20 seconds + 203 samples (12.7 ms): reproduces the sub-20 ms tail bug.
        let audio = try makeAudio(samples: 320_203)
        let store = try fixtureStore()
        let runtime = RecordingGigaAMRuntime(caps: .chunked(maxAudioSeconds: 20))
        let engine = GigaAMEngine(modelStore: store, runtime: runtime, chunkDuration: 20)

        try await engine.prepare()
        let segments = try await engine.transcribe(audio)

        #expect(await runtime.sampleCounts == [320_000])
        #expect(segments.count == 1)
    }

    @Test("Audio shorter than 20 ms returns no segments without calling runtime")
    func sub20msTrackReturnsEmpty() async throws {
        let audio = try makeAudio(samples: 203)
        let store = try fixtureStore()
        let runtime = RecordingGigaAMRuntime(caps: .longForm)
        let engine = GigaAMEngine(modelStore: store, runtime: runtime)

        try await engine.prepare()
        let segments = try await engine.transcribe(audio)

        #expect(await runtime.sampleCounts.isEmpty)
        #expect(segments.isEmpty)
    }

    @Test("SentencePiece token timings group into timed segments on punctuation and silence gaps")
    func tokenTimingsGroupIntoSegments() {
        let tokens: [GigaAMToken] = [
            .init(start: 0.20, end: 0.24, text: "▁П"),
            .init(start: 0.24, end: 0.36, text: "ривет"),
            .init(start: 0.36, end: 0.40, text: "!"),
            .init(start: 0.60, end: 0.72, text: "▁Как"),
            .init(start: 0.80, end: 0.96, text: "▁дела"),
            // 2.5 s pause without terminal punctuation should still start a new segment.
            .init(start: 3.46, end: 3.60, text: "▁От"),
            .init(start: 3.60, end: 3.80, text: "лично"),
            // A standalone SentencePiece space token still separates the next word.
            .init(start: 3.82, end: 3.84, text: "▁"),
            .init(start: 3.84, end: 3.96, text: "работает"),
            .init(start: 3.96, end: 4.00, text: "."),
        ]

        let segments = GigaAMEngine.segments(from: tokens)

        #expect(segments.map(\.text) == ["Привет!", "Как дела", "Отлично работает."])
        #expect(segments.map(\.start) == [0.20, 0.60, 3.46])
        #expect(segments.map(\.end) == [0.40, 0.96, 4.00])
    }

    @Test("Delayed punctuation after a long pause does not merge separate turns or stretch end times")
    func delayedPunctuationPreservesPause() {
        let delayedComma = GigaAMEngine.segments(from: [
            .init(start: 0.00, end: 0.04, text: "▁Да"),
            .init(start: 49.00, end: 49.04, text: ","),
            .init(start: 49.04, end: 49.08, text: "▁нет"),
        ])
        #expect(delayedComma.map(\.text) == ["Да,", "нет"])
        #expect(delayedComma.first?.end == 0.04)
        #expect(delayedComma.last?.start == 49.04)

        let delayedPeriod = GigaAMEngine.segments(from: [
            .init(start: 0.00, end: 0.04, text: "▁Да"),
            .init(start: 49.00, end: 49.04, text: "."),
            .init(start: 49.04, end: 49.08, text: "▁нет"),
        ])
        #expect(delayedPeriod.map(\.text) == ["Да.", "нет"])
        #expect(delayedPeriod.first?.end == 0.04)
        #expect(delayedPeriod.last?.start == 49.04)

        let nearbyComma = GigaAMEngine.segments(from: [
            .init(start: 0.00, end: 0.04, text: "▁Да"),
            .init(start: 0.04, end: 0.08, text: ","),
            .init(start: 0.12, end: 0.20, text: "▁нет"),
        ])
        #expect(nearbyComma.map(\.text) == ["Да, нет"])
        #expect(nearbyComma.first?.start == 0.00)
        #expect(nearbyComma.first?.end == 0.20)
    }

    @Test("GigaAM runtime failures remain retryable")
    func runtimeFailureIsRetryable() async throws {
        let engine = GigaAMEngine(
            modelStore: try fixtureStore(),
            runtime: FailingGigaAMRuntime())
        try await engine.prepare()

        await #expect(throws: GigaAMRuntimeFixtureError.self) {
            try await engine.transcribe(try makeAudio(seconds: 0.1))
        }
    }

    private func fixtureStore() throws -> GigaAMModelStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-gigaam-engine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let payload = Data("model".utf8)
        let manifest = GigaAMModelStore.Manifest(
            id: "gigaam-v4-e2e-rnnt-q8_0",
            fileName: "model.gguf",
            revision: "fixture",
            downloadURL: URL(string: "https://example.test/model.gguf")!,
            expectedBytes: Int64(payload.count),
            sha256: "9372c470eeadd5ecd9c3c74c2b3cb633f8e2f2fad799250a0f70d652b6b825e4")
        try payload.write(to: directory.appendingPathComponent(manifest.fileName))
        return GigaAMModelStore(directory: directory, manifest: manifest) { _, _, _ in
            Issue.record("an installed verified GigaAM model must not download")
        }
    }

    private func makeAudio(seconds: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-gigaam-audio-\(UUID().uuidString).caf")
        try TestAudio.write(to: url, seconds: seconds, sampleRate: 16_000) { _, _ in 0.2 }
        return url
    }

    private func makeAudio(samples: Int) throws -> URL {
        try makeAudio(seconds: Double(samples) / 16_000)
    }
}

private struct GigaAMRuntimeFixtureError: Error {}

private actor RecordingGigaAMRuntime: GigaAMRuntime {
    let caps: GigaAMCapabilities
    private(set) var sampleCounts: [Int] = []

    init(caps: GigaAMCapabilities = .longForm) {
        self.caps = caps
    }

    func prepare(model: URL) async throws {}
    func capabilities() async -> GigaAMCapabilities { caps }
    func transcribe(samples: [Float]) async throws -> [TranscriptSegment] {
        sampleCounts.append(samples.count)
        return [.init(start: 0, end: Double(samples.count) / 16_000, text: "фрагмент")]
    }
    func release() async {}
}

private actor FailingGigaAMRuntime: GigaAMRuntime {
    func prepare(model: URL) async throws {}
    func capabilities() async -> GigaAMCapabilities { .longForm }
    func transcribe(samples: [Float]) async throws -> [TranscriptSegment] {
        throw GigaAMRuntimeFixtureError()
    }
    func release() async {}
}
