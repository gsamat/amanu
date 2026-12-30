import CTinyASR
import Foundation

actor TinyASREngine: TranscriptionEngine {
    nonisolated let name = "tinyasr"
    nonisolated let model = TinyASRModelStore.id
    nonisolated let input: TranscriptionInput = .perTrack

    static let languages = ["en", "ru", "uk"]
    private let policy = Config.transcriptionLanguagePolicy(for: "tinyasr")
    private let store = TinyASRModelStore()
    private var models: Models?

    func prepare() async throws {
        try policy.validate(engine: name, model: model)
        try await store.download()
        models = try await DedicatedThread.run("tinyasr load") { [store] in try Models(store) }
    }

    func release() async { models = nil }

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        guard let models else { throw Failure(description: "TinyASR used before prepare()") }
        let cancellation = Progress(totalUnitCount: 1)
        return try await withTaskCancellationHandler {
            try await DedicatedThread.run("tinyasr") { [policy] in
                try models.decode(audio, policy: policy, cancellation: cancellation)
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    struct Word: Decodable {
        let text: String
        let start: Double
        let end: Double
    }

    static func segments(_ words: [Word], offset: TimeInterval) -> [TranscriptSegment] {
        var result: [TranscriptSegment] = []
        var first = 0
        for (index, word) in words.enumerated() {
            let next = index + 1
            let pause = next < words.count && words[next].start - word.end > 1
            let endsSentence = word.text.hasSuffix(".") || word.text.hasSuffix("?") || word.text.hasSuffix("!")
            guard pause || endsSentence || next - first >= 60 || next == words.count else { continue }

            result.append(TranscriptSegment(
                start: offset + words[first].start,
                end: offset + word.end,
                text: words[first..<next].map(\.text).joined(separator: " ")))
            first = next
        }
        return result
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    // The models are immutable after loading. Each track owns its own native file decoder.
    private final class Models: @unchecked Sendable {
        let asr: OpaquePointer
        let lid: OpaquePointer

        private static func string(_ buffer: [CChar]) -> String {
            String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }

        init(_ store: TinyASRModelStore) throws {
            let data = try store.unpack()
            var error = [CChar](repeating: 0, count: 512)
            guard let asr = tinyasr_load(data.asr, data.asr.count, data.vad, data.vad.count, &error, 512)
            else { throw Failure(description: "TinyASR: " + Self.string(error)) }
            guard let lid = tinylid_load(data.lid, data.lid.count) else {
                tinyasr_free(asr)
                throw Failure(description: "TinyLID failed to load")
            }
            self.asr = asr
            self.lid = lid
            guard tinylid_set_vad(lid, data.vad, data.vad.count) == 0 else {
                throw Failure(description: "TinyLID failed to load Silero VAD")
            }
            tinyasr_set_threads(asr, 4)
        }

        deinit {
            tinyasr_free(asr)
            tinylid_free(lid)
        }

        func decode(_ audio: URL, policy: TranscriptionLanguagePolicy,
                    cancellation: Progress) throws -> [TranscriptSegment] {
            // Only input errors retire the recording. A decoder failure can be retried.
            func read<T>(_ work: () throws -> T) throws -> T {
                do { return try work() }
                catch is CancellationError { throw CancellationError() }
                catch { throw WhisperEngine.EngineError.unreadableAudio(audio, error) }
            }
            let reader = try read { try WhisperPCMReader(audio: audio, maximumSamples: 30 * 16_000) }
            var file: OpaquePointer?
            defer { tinyasr_file_free(file) }
            var words: [Word] = []
            var skipped = 0

            func drain(_ file: OpaquePointer) throws {
                while let json = tinyasr_file_next(file) {
                    if cancellation.isCancelled { throw CancellationError() }
                    let data = Data(bytes: json, count: strlen(json))
                    words += try JSONDecoder().decode([Word].self, from: data)
                }
            }

            while let samples = try read(reader.nextChunk) {
                if cancellation.isCancelled { throw CancellationError() }
                if file == nil {
                    guard let language = try language(for: samples, policy: policy) else {
                        // A track may start with several minutes of silence.
                        skipped += samples.count
                        continue
                    }
                    var error = [CChar](repeating: 0, count: 512)
                    file = tinyasr_file_new(asr, language, 0, &error, 512)
                    guard file != nil else { throw Failure(description: "TinyASR: " + Self.string(error)) }
                }
                if let file {
                    tinyasr_file_push(file, samples, samples.count)
                    try drain(file)
                }
            }
            guard let file else { return [] }
            tinyasr_file_finish(file)
            try drain(file)
            let offset = Double(skipped) / WhisperPCMReader.sampleRate
            return TinyASREngine.segments(words, offset: offset)
        }

        private func language(for samples: [Float], policy: TranscriptionLanguagePolicy) throws -> String? {
            if let fixed = policy.fixedLanguage { return fixed }
            let expected = policy.expectedLanguages.filter(TinyASREngine.languages.contains)
            let candidates = expected.isEmpty ? TinyASREngine.languages : expected
            var code = [CChar](repeating: 0, count: 32)
            switch tinylid_detect(lid, samples, samples.count, candidates.joined(separator: ","), &code, 32, nil) {
            case 1: return Self.string(code)
            case 0: return nil
            default: throw Failure(description: "TinyLID language detection failed")
            }
        }
    }
}
