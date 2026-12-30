import Foundation
import Testing

@testable import amanu

struct TinyASRTests {
    @Test("An explicit TinyASR choice stays local even with a cloud key")
    func selection() {
        #expect(Platform.supportsLocalEngine("tinyasr"))
        #expect(EngineResolver.resolveEngine(
            configured: "tinyasr", hasKey: true, localModels: true) == .local)
        let engine = EngineResolver.localEngine(named: "tinyasr")
        #expect(engine.name == "tinyasr")
        #expect(engine.input == .perTrack)
    }

    @Test("TinyASR accepts Auto and only the three languages in its pack")
    func languages() throws {
        for policy in [TranscriptionLanguagePolicy.automatic, .fixed("ru"), .fixed("en"), .fixed("uk")] {
            try policy.validate(engine: "tinyasr", model: "en-ru-uk")
        }
        #expect(throws: TranscriptionLanguagePolicy.ConfigurationError.self) {
            try TranscriptionLanguagePolicy.fixed("de").validate(engine: "tinyasr", model: "en-ru-uk")
        }
    }

    @Test("An unsupported language is rejected before downloading TinyASR",
          .freshHome(config: #"{"transcription":{"language_mode":"fixed","language":"de"}}"#))
    func invalidConfiguration() async {
        await #expect(throws: TranscriptionLanguagePolicy.ConfigurationError.self) {
            try await TinyASREngine().prepare()
        }
        #expect(!FileManager.default.fileExists(atPath: TinyASRModelStore().directory.path))
    }

    @Test("An interrupted TinyASR download is not offered as ready", .freshHome)
    func partialDownload() throws {
        let store = TinyASRModelStore()
        try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
        try Data([1]).write(to: store.directory.appendingPathComponent("en-ru-uk.tzf.gz"))
        let model = ModelStorage().tinyASRModel()
        #expect(!model.isDownloaded)
    }

    @Test("Deleting the only selected engine disables transcription", .freshHome)
    func deletion() {
        let model = ModelStorage().tinyASRModel()
        let choice = TranscriptionChoice(cloud: false, local: true, provider: "openai", localEngine: "tinyasr")
        let updates = ModelStorage.updatesAfterDeleting(model.kind, choice: choice, liveEnabled: false)
        #expect(updates.first?.path == ["transcription", "enabled"])
        #expect(updates.first?.value as? Bool == false)
    }

    @Test("TinyASR restores leading silence and splits on pauses")
    func timings() throws {
        let words = try JSONDecoder().decode([TinyASREngine.Word].self, from: Data("""
            [{"text":"Добрый","start":0.5,"end":0.9},{"text":"день","start":1,"end":1.2},
             {"text":"Hello!","start":3,"end":4}]
            """.utf8))
        let segments = TinyASREngine.segments(words, offset: 30)
        #expect(segments.map(\.text) == ["Добрый день", "Hello!"])
        #expect(segments.map(\.start) == [30.5, 33])
        #expect(segments.map(\.end) == [31.2, 34])
    }

    @Test("TinyASR keeps a one-second pause and splits at sentence endings")
    func sentences() {
        let segments = TinyASREngine.segments([
            .init(text: "Ты", start: 0, end: 0.5),
            .init(text: "здесь?", start: 1.5, end: 2),
            .init(text: "Да!", start: 2, end: 3),
            .init(text: "Слушаю.", start: 3, end: 4),
            .init(text: "Говори", start: 4, end: 5),
        ], offset: 30)
        #expect(segments.map(\.text) == ["Ты здесь?", "Да!", "Слушаю.", "Говори"])
        #expect(segments.map(\.start) == [30, 32, 33, 34])
        #expect(segments.map(\.end) == [32, 33, 34, 35])
    }

    @Test("TinyASR caps uninterrupted speech at 60 words and keeps the last word")
    func wordLimit() {
        let words = (0...60).map { TinyASREngine.Word(text: String($0), start: Double($0), end: Double($0 + 1)) }
        let segments = TinyASREngine.segments(words, offset: 0)
        #expect(segments.map(\.text) == [words.prefix(60).map(\.text).joined(separator: " "), "60"])
        #expect(segments.map(\.start) == [0, 60])
        #expect(segments.map(\.end) == [60, 61])
        #expect(TinyASREngine.segments([], offset: 30).isEmpty)
    }

    @Test("The published TinyASR pack recognises speech with word timestamps",
          .enabled(if: ProcessInfo.processInfo.environment["AMANU_TINYASR_AUDIO"] != nil),
          .freshHome)
    func publishedModel() async throws {
        let env = ProcessInfo.processInfo.environment
        let audio = URL(fileURLWithPath: try #require(env["AMANU_TINYASR_AUDIO"]))
        let engine = TinyASREngine()
        try await engine.prepare()
        let segments = try await engine.transcribe(audio)
        let missing = Home.current.url.appendingPathComponent("missing.caf")
        do {
            _ = try await engine.transcribe(missing)
            Issue.record("Missing audio must fail")
        } catch {
            #expect((error as? TranscriptionFailure)?.isPermanent == true)
        }
        await engine.release()
        #expect(!segments.isEmpty)
        #expect(segments.allSatisfy { !$0.text.isEmpty && $0.start >= 0 && $0.end >= $0.start })
        if let expected = env["AMANU_TINYASR_EXPECT"] {
            #expect(segments.contains { $0.text.localizedCaseInsensitiveContains(expected) })
        }
    }
}
