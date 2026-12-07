import AVFoundation
import Foundation

actor ElevenLabsEngine: TranscriptionEngine {
    enum EngineError: TranscriptionFailure, CustomStringConvertible {
        case noAPIKey, empty
        var isPermanent: Bool { self == .empty }
        var isEnvironmental: Bool { self == .noAPIKey }
        var description: String {
            switch self {
            case .noAPIKey: "no ElevenLabs API key — put one in \(Config.elevenLabsKeyPath.path) (chmod 600), set ELEVENLABS_API_KEY, or configure transcription.elevenlabs.api_key_path"
            case .empty: "elevenlabs returned no speech"
            }
        }
    }
    private static let endpoint = URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!
    nonisolated let name = "elevenlabs", model = "scribe_v2", input: TranscriptionInput = .multichannel
    private let apiKey: String, http: CloudHTTP, fixedLanguage: String?
    init(apiKey: String? = nil, session: URLSession = .shared, retry: CloudHTTP.RetryPolicy = .standard, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) throws {
        let policy = Config.transcriptionLanguagePolicy(for: "elevenlabs")
        try policy.validate(engine: "elevenlabs", model: "scribe_v2")
        guard let key = apiKey ?? Config.elevenLabsKey() else { throw EngineError.noAPIKey }
        self.apiKey = key
        fixedLanguage = policy.fixedLanguage
        http = CloudHTTP(service: .elevenLabs, session: session, retry: retry, sleep: sleep)
    }
    func prepare() async throws {}
    func release() async {}
    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        let duration = try await AVURLAsset(url: audio).load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: audio.path]) }
        let channels = Int((try AVAudioFile(forReading: audio)).processingFormat.channelCount)
        var all: [TranscriptSegment] = []
        for index in 0..<channels {
            let channel: Int? = channels > 1 ? index : nil, cache = cacheURL(for: audio, channel: channel)
            let response: Response
            if let cached = try? Data(contentsOf: cache), let decoded = try? JSONDecoder().decode(Response.self, from: cached) {
                response = decoded
            } else {
                let upload = channel.map { FileManager.default.temporaryDirectory.appendingPathComponent("amanu-elevenlabs-\(UUID().uuidString)-channel\($0 + 1).m4a") } ?? audio
                defer { if channel != nil { try? FileManager.default.removeItem(at: upload) } }
                if let channel {
                    try await Task.detached(priority: .utility) { try AudioChannelExtractor.extract(channel: channel, from: audio, to: upload) }.value
                }
                let data = try await http.sendMultipart(to: Self.endpoint, fields: Self.requestFields(language: fixedLanguage), file: upload, key: apiKey, what: "transcription", timeout: 1800)
                response = try http.decode(Response.self, from: data, what: "transcription")
                try? data.write(to: cache, options: .atomic)
            }
            all += Self.segments(from: response, duration: duration, channel: channel)
        }
        guard !all.isEmpty else { throw EngineError.empty }
        return all.sorted { $0.start < $1.start }
    }
    func cacheURL(for audio: URL, channel: Int?) -> URL {
        ProviderCache.url(in: audio.deletingLastPathComponent(), provider: .elevenLabs, parts: [audio.lastPathComponent, model] + Self.requestFields(language: fixedLanguage).map { "\($0.0)=\($0.1)" }, suffix: channel.map { "channel\($0 + 1)" })
    }
    static func requestFields(language: String? = nil) -> [(String, String)] {
        [("model_id", "scribe_v2"), ("timestamps_granularity", "word"), ("tag_audio_events", "false"), ("diarize", "true")] + (language.map { [("language_code", $0)] } ?? [])
    }
    struct Response: Decodable, Sendable {
        struct Word: Decodable, Sendable {
            let start: TimeInterval, end: TimeInterval, text: String, type: String, speaker_id: String?
        }
        let text: String?
        let words: [Word]
    }
    static func segments(from response: Response, duration: TimeInterval, channel: Int?) -> [TranscriptSegment] {
        guard duration.isFinite, duration > 0 else { return [] }
        var turns: [(start: TimeInterval, end: TimeInterval, text: String, speaker: String)] = [], lastSpeaker: String?
        for word in response.words {
            guard word.start.isFinite, word.end.isFinite else { continue }
            let rawSpeaker = word.speaker_id ?? lastSpeaker ?? "speaker"
            let speaker = (channel.map { String($0 + 1) } ?? "") + label(rawSpeaker)
            if word.type == "spacing" {
                if let last = turns.indices.last, turns[last].speaker == speaker { turns[last].text += word.text }
                continue
            }
            guard word.type == "word" else { continue }
            let start = max(0, word.start), end = min(duration, word.end)
            guard start < duration, end > start else { continue }
            lastSpeaker = rawSpeaker
            if let last = turns.indices.last, turns[last].speaker == speaker, start - turns[last].end <= 1.5 {
                turns[last].text += word.text
                turns[last].end = max(turns[last].end, end)
            } else {
                turns.append((start, end, word.text, speaker))
            }
        }
        let segments: [TranscriptSegment] = turns.compactMap { turn in
            let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : TranscriptSegment(start: turn.start, end: turn.end, text: text, speaker: turn.speaker.isEmpty ? nil : turn.speaker)
        }
        if !segments.isEmpty { return segments }
        let text = (response.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? [] : [TranscriptSegment(start: 0, end: duration, text: text, speaker: channel.map { String($0 + 1) })]
    }
    private static func label(_ speaker: String) -> String {
        guard speaker.hasPrefix("speaker_"), let index = Int(speaker.dropFirst("speaker_".count)), (0..<52).contains(index) else { return speaker == "speaker" ? "" : speaker }
        let letter = UnicodeScalar(UInt8(65 + index % 26))
        return index < 26 ? String(letter) : "A\(letter)"
    }
}
