import CTranscribe
import Foundation

struct GigaAMCapabilities: Equatable, Sendable {
    /// True when the loaded model handles long audio internally via
    /// `TRANSCRIBE_FEATURE_LONG_FORM` and reports `max_audio_ms == 0`.
    let handlesLongForm: Bool
    /// Single-call audio limit in seconds when `handlesLongForm` is false.
    let maxAudioSeconds: TimeInterval?

    static let longForm = GigaAMCapabilities(handlesLongForm: true, maxAudioSeconds: nil)

    static func chunked(maxAudioSeconds: TimeInterval? = 20) -> GigaAMCapabilities {
        GigaAMCapabilities(handlesLongForm: false, maxAudioSeconds: maxAudioSeconds)
    }
}

protocol GigaAMRuntime: Sendable {
    func prepare(model: URL) async throws
    func capabilities() async -> GigaAMCapabilities
    func transcribe(samples: [Float]) async throws -> [TranscriptSegment]
    func release() async
}

struct GigaAMToken: Equatable, Sendable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
}

/// Russian local transcription through Handy's transcribe.cpp GigaAM port.
///
/// Modern transcribe.cpp models (v0.4.1+, including GigaAM v4) expose
/// `TRANSCRIBE_FEATURE_LONG_FORM` with `max_audio_ms == 0` and handle long
/// recordings internally with overlapping windows. Passing the whole track in
/// one call avoids cutting words at arbitrary seams and eliminates failures on
/// sub-20 ms tail chunks. Older/bounded models fall back to bounded chunking.
actor GigaAMEngine: TranscriptionEngine {
    enum Progress: Equatable, Sendable {
        case downloading(GigaAMModelStore.Progress)
        case transcribing(Double)
    }

    enum EngineError: Swift.Error, TranscriptionFailure, CustomStringConvertible {
        case unreadableAudio(URL, Swift.Error?)
        case invalidChunkDuration

        var isPermanent: Bool {
            switch self {
            case .unreadableAudio: return true
            case .invalidChunkDuration: return false
            }
        }

        var description: String {
            switch self {
            case .unreadableAudio(let url, let error):
                return "unreadable or empty audio \(url.lastPathComponent)"
                    + (error.map { ": \($0)" } ?? "")
            case .invalidChunkDuration: return "GigaAM chunk duration must be greater than zero"
            }
        }
    }

    /// transcribe.cpp rejects audio shorter than ~20 ms (320 samples at 16 kHz)
    /// as invalid / too short, because there is not even one STFT window.
    static let minimumSamples = 320
    private static let fallbackChunkDuration: TimeInterval = 20
    private static let readBatchSamples = 60 * 16_000

    nonisolated let name = "gigaam"
    nonisolated let model: String
    nonisolated let input: TranscriptionInput = .perTrack

    private let modelStore: GigaAMModelStore
    private let runtime: any GigaAMRuntime
    private let languagePolicy: TranscriptionLanguagePolicy
    private let explicitChunkDuration: TimeInterval?
    private let progress: @Sendable (Progress) -> Void

    init(
        modelStore: GigaAMModelStore = .init(),
        runtime: any GigaAMRuntime = GigaAMCPPRuntime(),
        chunkDuration: TimeInterval? = nil,
        progress: @escaping @Sendable (Progress) -> Void = { _ in }
    ) {
        self.modelStore = modelStore
        self.runtime = runtime
        languagePolicy = Config.transcriptionLanguagePolicy(for: "gigaam")
        explicitChunkDuration = chunkDuration
        self.progress = progress
        model = modelStore.manifest.id
    }

    func prepare() async throws {
        try languagePolicy.validate(engine: name, model: model)
        let modelURL = try await modelStore.download { [progress] update in
            progress(.downloading(update))
        }
        try await runtime.prepare(model: modelURL)
    }

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        if let explicitChunkDuration, Int((explicitChunkDuration * 16_000).rounded()) <= 0 {
            throw EngineError.invalidChunkDuration
        }
        let caps = await runtime.capabilities()
        if explicitChunkDuration == nil, caps.handlesLongForm {
            return try await transcribeWholeTrack(audio)
        }
        let chunkSeconds = explicitChunkDuration ?? caps.maxAudioSeconds ?? Self.fallbackChunkDuration
        let maximumSamples = Int((chunkSeconds * 16_000).rounded())
        guard maximumSamples > 0 else { throw EngineError.invalidChunkDuration }
        return try await transcribeChunked(audio, maximumSamples: maximumSamples)
    }

    private func transcribeWholeTrack(_ audio: URL) async throws -> [TranscriptSegment] {
        let reader: WhisperPCMReader
        do {
            reader = try WhisperPCMReader(audio: audio, maximumSamples: Self.readBatchSamples)
        } catch {
            throw EngineError.unreadableAudio(audio, error)
        }

        var samples: [Float] = []
        samples.reserveCapacity(max(reader.estimatedSampleCount, 0))
        while true {
            try Task.checkCancellation()
            let batch: [Float]
            do {
                guard let next = try reader.nextChunk() else { break }
                batch = next
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw EngineError.unreadableAudio(audio, error)
            }
            samples.append(contentsOf: batch)
        }

        guard samples.count >= Self.minimumSamples else {
            progress(.transcribing(1))
            return []
        }

        let segments = try await runtime.transcribe(samples: samples)
        progress(.transcribing(1))
        return segments
    }

    private func transcribeChunked(_ audio: URL, maximumSamples: Int) async throws -> [TranscriptSegment] {
        let reader: WhisperPCMReader
        do {
            reader = try WhisperPCMReader(audio: audio, maximumSamples: maximumSamples)
        } catch {
            throw EngineError.unreadableAudio(audio, error)
        }

        var result: [TranscriptSegment] = []
        var processed = 0
        while true {
            let samples: [Float]
            do {
                guard let next = try reader.nextChunk() else { break }
                samples = next
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw EngineError.unreadableAudio(audio, error)
            }
            try Task.checkCancellation()
            let chunkStart = Double(processed) / 16_000
            processed += samples.count
            // A tiny tail shorter than one STFT frame cannot contain speech
            // and would make transcribe_run reject the whole track.
            if samples.count >= Self.minimumSamples {
                let chunkSegments = try await runtime.transcribe(samples: samples)
                for segment in chunkSegments {
                    let trimmed = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    result.append(.init(
                        start: chunkStart + segment.start,
                        end: chunkStart + segment.end,
                        text: trimmed))
                }
            }
            let total = max(reader.estimatedSampleCount, processed)
            progress(.transcribing(min(1, Double(processed) / Double(total))))
        }
        progress(.transcribing(1))
        return result
    }

    func release() async { await runtime.release() }

    /// Assemble SentencePiece token timings (such as GigaAM v4's RNNT output,
    /// where `transcribe.cpp` reports token-level timestamps and zero
    /// pre-grouped segments) into timed segments suitable for interleaving two
    /// tracks in a conversation.
    ///
    /// Mirrors `ParakeetEngine`'s grouping: break on a silence gap (> 1 s),
    /// sentence-ending punctuation, or a hard word cap so long unpunctuated
    /// turns still split cleanly.
    static func segments(from tokens: [GigaAMToken]) -> [TranscriptSegment] {
        struct TimedWord {
            var start: TimeInterval
            var end: TimeInterval
            /// End of the last spoken (non-punctuation) token in this word.
            /// RNNT decoders can emit punctuation right before a later turn
            /// after a long pause; measuring pauses from speech prevents that
            /// punctuation from stretching a turn across silence.
            var speechEnd: TimeInterval
            var text: String
        }

        // Punctuation emitted immediately after a word extends that word's end
        // timestamp; punctuation emitted after a noticeable gap belongs to the
        // text of the preceding word without dragging its timestamp forward.
        let contiguousPunctuationGap: TimeInterval = 0.25

        var words: [TimedWord] = []
        var pendingWordBreak = false
        for token in tokens {
            guard !token.text.isEmpty else { continue }
            let startsWord = pendingWordBreak || token.text.hasPrefix("▁") || token.text.hasPrefix(" ")
            let piece = token.text
                .replacingOccurrences(of: "▁", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !piece.isEmpty else {
                if startsWord { pendingWordBreak = true }
                continue
            }
            pendingWordBreak = false
            let tokenEnd = max(token.start, token.end)
            if startsWord || words.isEmpty {
                words.append(TimedWord(
                    start: token.start, end: tokenEnd, speechEnd: tokenEnd, text: piece))
            } else {
                let lastIndex = words.count - 1
                words[lastIndex].text += piece
                if piece.allSatisfy(\.isPunctuation) {
                    if token.start - words[lastIndex].speechEnd <= contiguousPunctuationGap {
                        words[lastIndex].end = max(words[lastIndex].end, tokenEnd)
                    }
                } else {
                    words[lastIndex].end = max(words[lastIndex].end, tokenEnd)
                    words[lastIndex].speechEnd = max(words[lastIndex].speechEnd, tokenEnd)
                }
            }
        }

        var out: [TranscriptSegment] = []
        var current: [TimedWord] = []

        func flush() {
            guard let first = current.first, let last = current.last else { return }
            let text = current.map(\.text).joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                out.append(TranscriptSegment(
                    start: first.start,
                    end: max(first.start, last.end),
                    text: text))
            }
            current = []
        }

        for word in words {
            if let last = current.last, word.start - last.speechEnd > 1.0 {
                flush()
            }
            current.append(word)
            let endsSentence = word.text.hasSuffix(".")
                || word.text.hasSuffix("?")
                || word.text.hasSuffix("!")
                || word.text.hasSuffix("…")
            if endsSentence || current.count >= 60 {
                flush()
            }
        }
        flush()
        return out
    }
}

private final class GigaAMCPPRuntime: GigaAMRuntime, @unchecked Sendable {
    enum RuntimeError: Swift.Error, CustomStringConvertible {
        case openFailed(String)
        case notPrepared
        case runFailed(String)

        var description: String {
            switch self {
            case .openFailed(let message): return "transcribe.cpp could not load GigaAM: \(message)"
            case .notPrepared: return "GigaAM used before prepare()"
            case .runFailed(let message): return "GigaAM transcription failed: \(message)"
            }
        }
    }

    private let lock = NSLock()
    private var session: OpaquePointer?

    func prepare(model: URL) async throws {
        try await DedicatedThread.run("gigaam load") { [self] in try load(model) }
    }

    func capabilities() async -> GigaAMCapabilities {
        lock.withLock {
            guard let session, let model = transcribe_get_model(session) else {
                return .chunked()
            }
            var caps = transcribe_capabilities()
            transcribe_capabilities_init(&caps)
            let hasCaps = transcribe_model_get_capabilities(model, &caps) == TRANSCRIBE_OK
            let longForm = transcribe_model_supports(model, TRANSCRIBE_FEATURE_LONG_FORM)
            if longForm && (!hasCaps || caps.max_audio_ms == 0) {
                return .longForm
            }
            let maxSeconds: TimeInterval? = hasCaps && caps.max_audio_ms > 0
                ? Double(caps.max_audio_ms) / 1000
                : nil
            return .chunked(maxAudioSeconds: maxSeconds)
        }
    }

    private func load(_ model: URL) throws {
        try lock.withLock {
            if session != nil { return }
            var opened: OpaquePointer?
            let status = model.path.withCString {
                transcribe_open($0, nil, nil, &opened)
            }
            guard status == TRANSCRIBE_OK, let opened else {
                throw RuntimeError.openFailed(Self.message(status))
            }
            session = opened
        }
    }

    func transcribe(samples: [Float]) async throws -> [TranscriptSegment] {
        let state = GigaAMRunState()
        return try await withTaskCancellationHandler {
            try await DedicatedThread.run("gigaam") { [self] in try decode(samples, state) }
        } onCancel: {
            state.cancel()
        }
    }

    private func decode(_ samples: [Float], _ state: GigaAMRunState) throws -> [TranscriptSegment] {
        guard samples.count >= GigaAMEngine.minimumSamples else { return [] }
        return try lock.withLock {
            guard let session else { throw RuntimeError.notPrepared }
            transcribe_set_abort_callback(session, { opaque in
                guard let opaque else { return false }
                return Unmanaged<GigaAMRunState>.fromOpaque(opaque)
                    .takeUnretainedValue().cancelled
            }, Unmanaged.passUnretained(state).toOpaque())
            defer { transcribe_set_abort_callback(session, nil, nil) }
            var params = transcribe_run_params()
            transcribe_run_params_init(&params)
            params.language = nil
            let status = samples.withUnsafeBufferPointer {
                transcribe_run(session, $0.baseAddress, Int32($0.count), &params)
            }
            if status == TRANSCRIBE_ERR_ABORTED { throw CancellationError() }
            if status == TRANSCRIBE_ERR_INPUT_TOO_SHORT { return [] }
            guard status == TRANSCRIBE_OK else {
                throw RuntimeError.runFailed(Self.message(status))
            }
            let duration = Double(samples.count) / 16_000
            let segmentCount = Int(transcribe_n_segments(session))
            if segmentCount > 0 {
                var segments: [TranscriptSegment] = []
                segments.reserveCapacity(segmentCount)
                for index in 0..<segmentCount {
                    var row = transcribe_segment()
                    transcribe_segment_init(&row)
                    guard transcribe_get_segment(session, Int32(index), &row) == TRANSCRIBE_OK,
                          let raw = row.text
                    else { continue }
                    let text = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let start = max(0, Double(row.t0_ms) / 1000)
                    let end = max(start, Double(row.t1_ms) / 1000)
                    segments.append(.init(start: start, end: end, text: text))
                }
                if !segments.isEmpty { return segments }
            }
            let wordCount = Int(transcribe_n_words(session))
            if wordCount > 0 {
                var wordTokens: [GigaAMToken] = []
                wordTokens.reserveCapacity(wordCount)
                for index in 0..<wordCount {
                    var row = transcribe_word()
                    transcribe_word_init(&row)
                    guard transcribe_get_word(session, Int32(index), &row) == TRANSCRIBE_OK,
                          let raw = row.text
                    else { continue }
                    let start = max(0, Double(row.t0_ms) / 1000)
                    let end = max(start, Double(row.t1_ms) / 1000)
                    wordTokens.append(.init(start: start, end: end, text: "▁" + String(cString: raw)))
                }
                let segments = GigaAMEngine.segments(from: wordTokens)
                if !segments.isEmpty { return segments }
            }
            let tokenCount = Int(transcribe_n_tokens(session))
            if tokenCount > 0 {
                var tokens: [GigaAMToken] = []
                tokens.reserveCapacity(tokenCount)
                for index in 0..<tokenCount {
                    var row = transcribe_token()
                    transcribe_token_init(&row)
                    guard transcribe_get_token(session, Int32(index), &row) == TRANSCRIBE_OK,
                          let raw = row.text
                    else { continue }
                    let start = max(0, Double(row.t0_ms) / 1000)
                    let end = max(start, Double(row.t1_ms) / 1000)
                    tokens.append(.init(start: start, end: end, text: String(cString: raw)))
                }
                let segments = GigaAMEngine.segments(from: tokens)
                if !segments.isEmpty { return segments }
            }
            guard let raw = transcribe_full_text(session) else { return [] }
            let text = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return [] }
            return [.init(start: 0, end: duration, text: text)]
        }
    }

    func release() async {
        lock.withLock {
            transcribe_session_free(session)
            session = nil
        }
    }

    deinit {
        lock.withLock {
            if let session {
                transcribe_session_free(session)
            }
        }
    }

    private static func message(_ status: transcribe_status) -> String {
        String(cString: transcribe_status_string(Int32(status.rawValue)))
    }
}

private final class GigaAMRunState: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var cancelled: Bool { lock.withLock { value } }
    func cancel() { lock.withLock { value = true } }
}
