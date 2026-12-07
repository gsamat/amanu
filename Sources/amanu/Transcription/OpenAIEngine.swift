import AVFoundation
import Foundation

actor OpenAITranscriptionEngine: TranscriptionEngine {
    enum EngineError: TranscriptionFailure, CustomStringConvertible {
        case noAPIKey, empty
        var isPermanent: Bool { self == .empty }
        var isEnvironmental: Bool { self == .noAPIKey }
        var description: String {
            self == .noAPIKey ? "no OpenAI API key — put one in \(Config.openAIKeyPath.path) (chmod 600) or set OPENAI_API_KEY" : "openai returned no speech"
        }
    }

    private static let endpoint = URL(string: "https://api.openai.com/v1/audio/transcriptions")!
    static let defaultRequestLimit: Int64 = 25 * 1_048_576, defaultDurationLimit: TimeInterval = 300
    static let parallelPieces = 8, maxKnownVoices = 4, streamAttempts = 3

    nonisolated let name = "openai", model: String, input: TranscriptionInput = .mixed
    private let apiKey: String, expected: [String], requestLimit: Int64, durationLimit: TimeInterval, http: CloudHTTP

    init(requestLimit: Int64 = OpenAITranscriptionEngine.defaultRequestLimit, durationLimit: TimeInterval = OpenAITranscriptionEngine.defaultDurationLimit, apiKey: String? = nil, session: URLSession = .shared, retry: CloudHTTP.RetryPolicy = .standard, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) throws {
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
        let dir = audio.deletingLastPathComponent(), slices = try await sliced(audio)
        defer { Self.discardSlices(slices, of: audio) }
        guard let firstSlice = slices.first else { throw EngineError.empty }
        let count = slices.count
        if count > 1 { note("\(count) pieces — the mix is over the API's limit") }
        let prefix: @Sendable (Int) -> String? = { count > 1 ? "\($0 + 1)" : nil }
        let first = try await response(for: firstSlice, cache: cacheURL(in: dir, audio: audio, piece: 0, of: count), voices: [])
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
                    return (index, Self.segments(from: response, offset: slice.offset, labelPrefix: prefix(index), known: known))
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
    private func response(for slice: AudioSlicer.Slice, cache: URL, voices: [Voice]) async throws -> Response {
        if let cached = try? Data(contentsOf: cache), let decoded = try? JSONDecoder().decode(Response.self, from: cached) {
            note("reusing cached \(cache.lastPathComponent)")
            return decoded
        }
        var ending = ""
        for attempt in 1...Self.streamAttempts {
            let raw = try await http.sendMultipart(to: Self.endpoint, fields: Self.fields(model: model, expected: expected, voices: voices), file: slice.url, key: apiKey, what: "transcription", timeout: 300, retryTransportErrors: true)
            if let decoded = Self.parse(raw) {
                try? JSONEncoder().encode(decoded).write(to: cache, options: .atomic)
                return decoded
            }
            ending = String(decoding: raw.suffix(400), as: UTF8.self)
            note("\(slice.url.lastPathComponent) stopped before it was finished (try \(attempt) of \(Self.streamAttempts)); it ended: \(ending)")
        }
        throw CloudHTTP.Failure.malformed(service: CloudService.openAI.rawValue, what: "transcription", body: ending)
    }
    static func parse(_ raw: Data) -> Response? {
        struct Event: Decodable { let type: String, text: String?, speaker: String?, start: TimeInterval?, end: TimeInterval? }
        var segments: [Response.Segment] = []
        for line in String(decoding: raw, as: UTF8.self).split(whereSeparator: \.isNewline) where line.hasPrefix("data: ") {
            guard let event = try? JSONDecoder().decode(Event.self, from: Data(line.dropFirst(6).utf8)) else { return nil }
            switch event.type {
            case "transcript.text.segment":
                guard let start = event.start, let end = event.end else { return nil }
                segments.append(.init(start: start, end: end, text: event.text ?? "", speaker: event.speaker))
            case "transcript.text.done": return Response(text: event.text, duration: nil, segments: segments)
            case "error": return nil
            default: continue
            }
        }
        return nil
    }
    struct Voice: Sendable { let name: String, sample: String }
    static func voiceSamples(in segments: [Response.Segment], labelPrefix: String) -> [(name: String, start: TimeInterval, length: TimeInterval)] {
        let bySpeaker = Dictionary(grouping: segments.filter { $0.end > $0.start }) { $0.speaker ?? "" }.filter { !$0.key.isEmpty }
        let talked = bySpeaker.mapValues { $0.reduce(0) { $0 + $1.end - $1.start } }
        return talked.keys.sorted { (talked[$0]!, $1) > (talked[$1]!, $0) }.compactMap { speaker in
            let longest = bySpeaker[speaker]!.max { $0.end - $0.start < $1.end - $1.start }!
            return longest.end - longest.start >= 2 ? (labelPrefix + speaker, longest.start, min(8, longest.end - longest.start)) : nil
        }.prefix(maxKnownVoices).map { $0 }
    }
    static func voices(from response: Response, in piece: URL, labelPrefix: String) -> [Voice] {
        voiceSamples(in: response.segments ?? [], labelPrefix: labelPrefix).compactMap {
            guard let wav = try? AudioClip.wav(from: piece, start: $0.start, length: $0.length, minimumDuration: 2.05) else { return nil }
            return Voice(name: $0.name, sample: "data:audio/wav;base64," + wav.base64EncodedString())
        }
    }
    private func sliced(_ audio: URL) async throws -> [AudioSlicer.Slice] {
        let whole = [AudioSlicer.Slice(url: audio, offset: 0)]
        guard let bytes = (try? FileManager.default.attributesOfItem(atPath: audio.path))?[.size] as? Int64 else { return whole }
        let file = try? AVAudioFile(forReading: audio), format = file?.processingFormat
        let minBytesPerSecond = format.map { Double(AudioSlicer.bitRate(sampleRate: $0.sampleRate, channels: $0.channelCount)) / 8 } ?? 0
        let duration = file.map { $0.processingFormat.sampleRate > 0 ? Double($0.length) / $0.processingFormat.sampleRate : 0 } ?? 0
        guard let length = AudioSlicer.sliceLength(bytes: bytes, duration: duration, limit: requestLimit, maxDuration: durationLimit, minimumBytesPerSecond: minBytesPerSecond) else { return whole }
        return try await AudioSlicer.slice(audio, every: length, into: Self.sliceDirectory(audio))
    }
    private static func sliceDirectory(_ audio: URL) -> URL { audio.deletingLastPathComponent().appendingPathComponent("openai-slices") }
    private static func discardSlices(_ slices: [AudioSlicer.Slice], of audio: URL) {
        if slices.contains(where: { $0.url != audio }) { try? FileManager.default.removeItem(at: sliceDirectory(audio)) }
    }
    static func fields(model: String, expected: [String], voices: [Voice]) -> [(String, String)] {
        var fields: [(String, String)] = [("model", model), ("response_format", "diarized_json"), ("chunking_strategy", "auto"), ("stream", "true")]
        if let language = languageField(for: expected) { fields.append(("language", language)) }
        return fields + voices.map { ("known_speaker_names[]", $0.name) } + voices.map { ("known_speaker_references[]", $0.sample) }
    }
    static func languageField(for expected: [String]) -> String? { MeetingLanguages.pin(for: expected) }
    func cacheURL(in dir: URL, audio: URL, piece index: Int, of count: Int, voices: [Voice] = []) -> URL {
        ProviderCache.url(in: dir, provider: .openAI, parts: [audio.lastPathComponent, model, Self.languageField(for: expected) ?? "detect", "\(requestLimit)", "\(durationLimit)", "\(count)"] + voices.flatMap { [$0.name, $0.sample] }, suffix: count > 1 ? "\(index + 1)" : nil)
    }
    static func segments(from response: Response, offset: TimeInterval, labelPrefix: String?, known: Set<String> = []) -> [TranscriptSegment] {
        if let segments = response.segments, !segments.isEmpty {
            return segments.compactMap { segment in
                let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let speaker = segment.speaker.map { label in known.contains(label) ? label : labelPrefix.map { "\($0)\(label)" } ?? label }
                return TranscriptSegment(start: segment.start + offset, end: max(segment.start, segment.end) + offset, text: text, speaker: speaker)
            }
        }
        let text = (response.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? [] : [TranscriptSegment(start: offset, end: offset + (response.duration ?? 0), text: text)]
    }
    struct Response: Codable, Sendable {
        struct Segment: Codable, Sendable { let start: TimeInterval, end: TimeInterval, text: String, speaker: String? }
        let text: String?, duration: TimeInterval?, segments: [Segment]?
    }
    private nonisolated func note(_ message: String) { FileHandle.standardError.write(Data("openai: \(message)\n".utf8)) }
}
