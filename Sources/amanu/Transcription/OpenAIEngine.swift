import AVFoundation
import Foundation

/// OpenAI's diarizing transcription, over the mixed-down session audio.
///
/// The model is `gpt-4o-transcribe-diarize`, and it is the only one of
/// OpenAI's transcription models amanu can use: the others return running text
/// with no timings at all, and a transcript with no clock can be neither
/// aligned with the recording nor attributed to a speaker. This one returns
/// segments with start, end and a speaker label — the same shape AssemblyAI
/// returns, which is why both are `.mixed` engines and share everything
/// downstream.
///
/// Two things about the API leak into the code. Requests are capped at 25 MB,
/// which the mix passes at around 55 minutes, so a long meeting is cut into
/// pieces and the timings shifted back onto the session clock; the person who
/// recorded it never hears about any of this. And `chunking_strategy` is
/// required for anything over 30 seconds — the API refuses outright without
/// it, so it is always sent.
///
/// Every response is cached next to the audio (see `ProviderCache`), so a
/// retry after a crash re-renders from disk instead of re-uploading and
/// paying again.
actor OpenAITranscriptionEngine: TranscriptionEngine {
    enum EngineError: TranscriptionFailure, CustomStringConvertible {
        case noAPIKey
        case empty

        /// Only "there was no speech in this audio" is permanent; a silent
        /// recording will still be silent tomorrow. HTTP answers are
        /// classified by `CloudHTTP`.
        var isPermanent: Bool {
            if case .empty = self { return true }
            return false
        }

        var isEnvironmental: Bool {
            if case .noAPIKey = self { return true }
            return false
        }

        var description: String {
            switch self {
            case .noAPIKey:
                return "no OpenAI API key — put one in \(Config.openAIKeyPath.path)"
                    + " (chmod 600) or set OPENAI_API_KEY"
            case .empty:
                return "openai returned no speech"
            }
        }
    }

    private static let endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    /// The API's own per-request ceiling. Not a guess: 25 MB is what the
    /// documentation states and what a larger file is refused with.
    static let defaultRequestLimit: Int64 = 25 * 1_048_576
    /// The longest piece. The API refuses anything over 1400 seconds, and
    /// five-minute pieces sent in parallel finish much faster while still
    /// giving the diarizer plenty of each voice.
    static let defaultDurationLimit: TimeInterval = 300
    /// Bounded concurrency so slow uplinks do not time out or burst rate limits.
    static let parallelPieces = 8
    /// The API's maximum number of known speakers per request.
    static let maxKnownVoices = 4
    /// Tries per piece for a stream that stops before it is finished.
    static let streamAttempts = 3

    nonisolated let name = "openai"
    nonisolated let model: String
    nonisolated let input: TranscriptionInput = .mixed

    private let apiKey: String
    /// The languages this meeting may be in. Consulted for one decision only —
    /// whether a language can be named at all — because the API has no way to
    /// narrow detection to a set the way assemblyai's `expected_languages`
    /// does. See `languageField(for:)`.
    private let expected: [String]
    /// A parameter rather than a constant so the sliced path can be exercised
    /// against real audio and the real API without a meeting long enough to
    /// pass 25 MB — an hour of it, every time anyone wanted to check.
    private let requestLimit: Int64
    private let durationLimit: TimeInterval
    private let http: CloudHTTP

    /// Throws rather than failing at transcribe time — a missing key should
    /// show up in the log the moment the engine is picked, not an upload later.
    init(
        requestLimit: Int64 = OpenAITranscriptionEngine.defaultRequestLimit,
        durationLimit: TimeInterval = OpenAITranscriptionEngine.defaultDurationLimit,
        apiKey: String? = nil,
        session: URLSession = .shared,
        retry: CloudHTTP.RetryPolicy = .standard,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) throws {
        let policy = Config.transcriptionLanguagePolicy(for: "openai")
        try policy.validate(engine: "openai", model: Config.openAITranscriptionModel())
        guard let key = apiKey ?? Config.openAIKey() else { throw EngineError.noAPIKey }
        self.apiKey = key
        expected = policy.expectedLanguages
        model = Config.openAITranscriptionModel()
        self.requestLimit = requestLimit
        self.durationLimit = durationLimit
        http = CloudHTTP(service: .openAI, session: session, retry: retry, sleep: sleep)
    }

    func prepare() async throws {}
    func release() async {}

    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        let dir = audio.deletingLastPathComponent()
        let slices = try await sliced(audio)
        defer { Self.discardSlices(slices, of: audio) }
        guard let firstSlice = slices.first else { throw EngineError.empty }
        if slices.count > 1 {
            note("\(slices.count) pieces — the mix is over the API's limit")
        }

        let count = slices.count
        let prefix: @Sendable (Int) -> String? = { count > 1 ? "\($0 + 1)" : nil }
        let first = try await response(
            for: firstSlice, cache: cacheURL(in: dir, audio: audio, piece: 0, of: count), voices: [])
        let voices = prefix(0).map { Self.voices(from: first, in: firstSlice.url, labelPrefix: $0) } ?? []
        let known = Set(voices.map(\.name))
        var pieces = [0: Self.segments(from: first, offset: firstSlice.offset, labelPrefix: prefix(0))]

        try await withThrowingTaskGroup(of: (Int, [TranscriptSegment]).self) { group in
            var next = 1
            func start() {
                guard next < count else { return }
                let (index, slice) = (next, slices[next])
                let cache = cacheURL(in: dir, audio: audio, piece: index, of: count, voices: voices)
                next += 1
                group.addTask {
                    let response = try await self.response(for: slice, cache: cache, voices: voices)
                    return (index, Self.segments(
                        from: response, offset: slice.offset,
                        labelPrefix: prefix(index), known: known))
                }
            }
            for _ in 0..<Self.parallelPieces { start() }
            while let (index, segments) = try await group.next() {
                pieces[index] = segments
                start()
            }
        }
        let segments = pieces.keys.sorted().flatMap { pieces[$0]! }

        guard !segments.isEmpty else { throw EngineError.empty }
        return segments
    }

    private func response(
        for slice: AudioSlicer.Slice, cache: URL, voices: [Voice]
    ) async throws -> Response {
        if let cached = try? Data(contentsOf: cache),
           let decoded = try? JSONDecoder().decode(Response.self, from: cached) {
            note("reusing cached \(cache.lastPathComponent)")
            return decoded
        }
        var ending = ""
        for attempt in 1...Self.streamAttempts {
            let raw = try await send(slice.url, voices: voices)
            if let decoded = Self.parse(raw) {
                try? JSONEncoder().encode(decoded).write(to: cache, options: .atomic)
                return decoded
            }
            ending = String(decoding: raw.suffix(400), as: UTF8.self)
            note("\(slice.url.lastPathComponent) stopped before it was finished"
                + " (try \(attempt) of \(Self.streamAttempts)); it ended: \(ending)")
        }
        throw CloudHTTP.Failure.malformed(
            service: CloudService.openAI.rawValue, what: "transcription", body: ending)
    }

    /// An answer sent with `stream=true`: one `transcript.text.segment` event
    /// per utterance, pings between them, `transcript.text.done`, `[DONE]`.
    /// Nil for a stream that reports an error or ends before it says it is done.
    static func parse(_ raw: Data) -> Response? {
        struct Event: Decodable {
            let type: String
            let text: String?
            let speaker: String?
            let start: TimeInterval?
            let end: TimeInterval?
        }
        var segments: [Response.Segment] = []
        for line in String(decoding: raw, as: UTF8.self).split(whereSeparator: \.isNewline)
        where line.hasPrefix("data: ") {
            guard let event = try? JSONDecoder().decode(Event.self, from: Data(line.dropFirst(6).utf8))
            else { return nil }
            switch event.type {
            case "transcript.text.segment":
                guard let start = event.start, let end = event.end else { return nil }
                segments.append(.init(
                    start: start, end: end, text: event.text ?? "", speaker: event.speaker))
            case "transcript.text.done":
                return Response(text: event.text, duration: nil, segments: segments)
            case "error":
                return nil
            default:
                continue
            }
        }
        return nil
    }

    // MARK: - voices

    struct Voice: Sendable {
        let name: String
        let sample: String
    }

    static func voiceSamples(
        in segments: [Response.Segment], labelPrefix: String
    ) -> [(name: String, start: TimeInterval, length: TimeInterval)] {
        let bySpeaker = Dictionary(grouping: segments.filter { $0.end > $0.start }) { $0.speaker ?? "" }
            .filter { !$0.key.isEmpty }
        let talked = bySpeaker.mapValues { $0.reduce(0) { $0 + $1.end - $1.start } }
        return talked.keys.sorted { (talked[$0]!, $1) > (talked[$1]!, $0) }
            .compactMap { speaker in
                let longest = bySpeaker[speaker]!.max { $0.end - $0.start < $1.end - $1.start }!
                guard longest.end - longest.start >= 2 else { return nil }
                return (labelPrefix + speaker, longest.start, min(8, longest.end - longest.start))
            }
            .prefix(maxKnownVoices).map { $0 }
    }

    /// Cut 2–8 s voice references from the first piece. Samples truncated below
    /// OpenAI's 2 s minimum at piece EOF are skipped so they cannot trigger HTTP 400.
    static func voices(from response: Response, in piece: URL, labelPrefix: String) -> [Voice] {
        voiceSamples(in: response.segments ?? [], labelPrefix: labelPrefix).compactMap {
            guard let wav = try? AudioClip.wav(
                from: piece, start: $0.start, length: $0.length, minimumDuration: 2.05)
            else { return nil }
            return Voice(name: $0.name, sample: "data:audio/wav;base64," + wav.base64EncodedString())
        }
    }

    // MARK: - slicing

    private func sliced(_ audio: URL) async throws -> [AudioSlicer.Slice] {
        let whole = [AudioSlicer.Slice(url: audio, offset: 0)]
        let attributes = try? FileManager.default.attributesOfItem(atPath: audio.path)
        guard let bytes = attributes?[.size] as? Int64 else { return whole }
        let minBytesPerSecond: Double
        if let file = try? AVAudioFile(forReading: audio) {
            let format = file.processingFormat
            minBytesPerSecond = Double(AudioSlicer.bitRate(
                sampleRate: format.sampleRate, channels: format.channelCount)) / 8
        } else {
            minBytesPerSecond = 0
        }
        guard let length = AudioSlicer.sliceLength(
            bytes: bytes,
            duration: Self.duration(of: audio),
            limit: requestLimit,
            maxDuration: durationLimit,
            minimumBytesPerSecond: minBytesPerSecond
        ) else { return whole }
        return try await AudioSlicer.slice(audio, every: length, into: Self.sliceDirectory(audio))
    }

    private static func sliceDirectory(_ audio: URL) -> URL {
        audio.deletingLastPathComponent().appendingPathComponent("openai-slices")
    }

    /// The pieces are derived and disposable; the mix they came from is not.
    private static func discardSlices(_ slices: [AudioSlicer.Slice], of audio: URL) {
        guard slices.contains(where: { $0.url != audio }) else { return }
        try? FileManager.default.removeItem(at: sliceDirectory(audio))
    }

    private static func duration(of audio: URL) -> TimeInterval {
        guard let file = try? AVAudioFile(forReading: audio),
              file.processingFormat.sampleRate > 0
        else { return 0 }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    // MARK: - API

    /// One transcription request, streamed from a multipart body on disk.
    private func send(_ audio: URL, voices: [Voice]) async throws -> Data {
        try await http.sendMultipart(
            to: Self.endpoint, fields: Self.fields(model: model, expected: expected, voices: voices),
            file: audio, key: apiKey,
            what: "transcription", timeout: 300, retryTransportErrors: true)
    }

    static func fields(model: String, expected: [String], voices: [Voice]) -> [(String, String)] {
        var fields: [(String, String)] = [
            ("model", model),
            ("response_format", "diarized_json"),
            ("chunking_strategy", "auto"),
            ("stream", "true"),
        ]
        if let language = languageField(for: expected) {
            fields.append(("language", language))
        }
        fields += voices.map { ("known_speaker_names[]", $0.name) }
        fields += voices.map { ("known_speaker_references[]", $0.sample) }
        return fields
    }

    /// The `language` field for a request, or nil to let the model detect.
    /// The API has nothing beside it — no `expected_languages`, no candidate
    /// list — to express an expectation instead, so it follows the rule every
    /// such engine follows: `MeetingLanguages.pin(for:)`.
    static func languageField(for expected: [String]) -> String? {
        MeetingLanguages.pin(for: expected)
    }

    // MARK: - shaping

    /// Where one piece's response is cached: named for the model, the
    /// language sent, the request limit that decided the cut, and which piece
    /// of how many it is.
    func cacheURL(
        in dir: URL, audio: URL, piece index: Int, of count: Int, voices: [Voice] = []
    ) -> URL {
        ProviderCache.url(
            in: dir, provider: .openAI,
            parts: [
                audio.lastPathComponent, model, Self.languageField(for: expected) ?? "detect",
                "\(requestLimit)", "\(durationLimit)", "\(count)",
            ] + voices.flatMap { [$0.name, $0.sample] },
            suffix: count > 1 ? "\(index + 1)" : nil)
    }

    /// The response as amanu's segments: times moved onto the session clock,
    /// labels kept apart per piece. Pure, so the shifting and the labelling
    /// are testable without an API key.
    static func segments(
        from response: Response,
        offset: TimeInterval,
        labelPrefix: String?,
        known: Set<String> = []
    ) -> [TranscriptSegment] {
        if let segments = response.segments, !segments.isEmpty {
            return segments.compactMap { segment in
                let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let speaker = segment.speaker.map { label in
                    known.contains(label) ? label : labelPrefix.map { "\($0)\(label)" } ?? label
                }
                return TranscriptSegment(
                    start: segment.start + offset,
                    end: max(segment.start, segment.end) + offset,
                    text: text,
                    speaker: speaker
                )
            }
        }
        // No segments at all: a piece with speech but nothing the diarizer
        // would split. Keeping the flat text beats dropping the minutes.
        let text = (response.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        return [TranscriptSegment(
            start: offset,
            end: offset + (response.duration ?? 0),
            text: text
        )]
    }

    /// The slice of the API response amanu uses. Everything else it returns —
    /// usage, logprobs, the task name — is none of our business.
    struct Response: Codable, Sendable {
        struct Segment: Codable, Sendable {
            let start: TimeInterval
            let end: TimeInterval
            let text: String
            let speaker: String?
        }

        let text: String?
        let duration: TimeInterval?
        let segments: [Segment]?
    }

    /// Progress goes to stderr; the coordinator owns transcribe.log and only
    /// hears about outcomes.
    private nonisolated func note(_ message: String) {
        FileHandle.standardError.write(Data("openai: \(message)\n".utf8))
    }
}
