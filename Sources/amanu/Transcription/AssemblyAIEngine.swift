import AVFoundation
import CryptoKit
import Foundation

actor AssemblyAIEngine: TranscriptionEngine {
    enum EngineError: TranscriptionFailure, CustomStringConvertible {
        case noAPIKey, transcriptFailed(String), timedOut, empty
        var isPermanent: Bool {
            switch self {
            case .empty: true
            case .transcriptFailed(let message): message.lowercased().contains("no spoken audio")
            default: false
            }
        }
        var isEnvironmental: Bool { if case .noAPIKey = self { true } else { false } }
        var description: String {
            switch self {
            case .noAPIKey: "no AssemblyAI API key — put one in \(Config.assemblyAIKeyPath.path) (chmod 600), set ASSEMBLYAI_API_KEY, or add transcription.assemblyai.api_key to the config"
            case .transcriptFailed(let message): "assemblyai returned an error: \(message)"
            case .timedOut: "assemblyai transcript didn't finish in time — the job is kept, and the next attempt goes on waiting for it rather than uploading again"
            case .empty: "assemblyai returned no speech"
            }
        }
    }
    struct Timing: Sendable {
        var pollInterval: Duration = .seconds(10), pollTimeout: TimeInterval = 3 * 3600
        var tolerablePollFailures = 12, maxPollBackoff: Duration = .seconds(300)
    }

    private static let base = URL(string: "https://api.assemblyai.com/v2")!
    nonisolated let name = "assemblyai", model: String, input: TranscriptionInput = .multichannel
    private let apiKey: String, expected: [String], fixedLanguage: String?, speechModel: String?, http: CloudHTTP, timing: Timing

    init(apiKey: String? = nil, session: URLSession = .shared, retry: CloudHTTP.RetryPolicy = .standard, timing: Timing = Timing(), sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) throws {
        let policy = Config.transcriptionLanguagePolicy(for: "assemblyai")
        try policy.validate(engine: "assemblyai", model: "assemblyai")
        guard let key = apiKey ?? Config.assemblyAIKey() else { throw EngineError.noAPIKey }
        self.apiKey = key
        expected = policy.expectedLanguages
        fixedLanguage = policy.fixedLanguage
        speechModel = Config.assemblyAISpeechModel()
        http = CloudHTTP(service: .assemblyAI, session: session, retry: retry, sleep: sleep)
        self.timing = timing
        let lang = fixedLanguage.map { "fixed:\($0)" } ?? (expected.isEmpty ? "auto-detect" : expected.joined(separator: "+"))
        model = [speechModel ?? "universal", lang].joined(separator: " · ")
    }
    func prepare() async throws {}
    func release() async {}
    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        let audioDuration = try await Self.audioDuration(of: audio)
        let multichannel = try AVAudioFile(forReading: audio).processingFormat.channelCount > 1
        let cache = cacheURL(for: audio, multichannel: multichannel)
        let job = cache.deletingPathExtension().appendingPathExtension("job.json")
        let response: TranscriptResponse
        if let cached = try? Data(contentsOf: cache), let decoded = try? JSONDecoder().decode(TranscriptResponse.self, from: cached), decoded.status == "completed" {
            note("reusing cached \(cache.lastPathComponent)")
            response = decoded
        } else {
            let (decoded, raw) = try await result(of: audio, multichannel: multichannel, job: job)
            try? raw.write(to: cache, options: .atomic)
            try? FileManager.default.removeItem(at: job)
            response = decoded
        }
        guard let utterances = response.utterances, !utterances.isEmpty else {
            let text = (response.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw EngineError.empty }
            return [TranscriptSegment(start: 0, end: audioDuration, text: text)]
        }
        return Self.boundedSegments(utterances.map { TranscriptSegment(start: TimeInterval($0.start) / 1000, end: TimeInterval($0.end) / 1000, text: $0.text, speaker: $0.speaker) }, duration: audioDuration)
    }
    private func result(of audio: URL, multichannel: Bool, job: URL) async throws -> (TranscriptResponse, Data) {
        if let submitted = Self.submittedJob(at: job) {
            if let key = submitted.keyDigest, key != Self.digest(of: apiKey) {
                note("\(submitted.id) was submitted with another key — submitting again")
                try? FileManager.default.removeItem(at: job)
            } else {
                note("resuming \(submitted.id)")
                do { return try await poll(id: submitted.id, job: job) }
                catch let failure as CloudHTTP.Failure where failure.status == 404 || (submitted.keyDigest == nil && [401, 403].contains(failure.status ?? 0)) {
                    note("\(submitted.id) is gone (\(failure)) — submitting again")
                    try? FileManager.default.removeItem(at: job)
                }
            }
        }
        struct UploadResponse: Decodable { let upload_url: String }
        struct CreateResponse: Decodable { let id: String }
        let uploadURL = try await post("upload", contentType: "application/octet-stream", body: .file(audio), timeout: 900, what: "upload", retryTransportErrors: false, as: UploadResponse.self).upload_url
        let body = Self.requestBody(audioURL: uploadURL, expectedLanguages: expected, speechModel: speechModel, multichannel: multichannel, fixedLanguage: fixedLanguage)
        let id = try await post("transcript", contentType: "application/json", httpBody: try JSONSerialization.data(withJSONObject: body), what: "submit", as: CreateResponse.self).id
        note("submitted \(id)")
        try? JSONSerialization.data(withJSONObject: ["id": id, "key": Self.digest(of: apiKey)]).write(to: job, options: .atomic)
        return try await poll(id: id, job: job)
    }
    static func digest(of key: String) -> String { SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() }
    private static func submittedJob(at url: URL) -> (id: String, keyDigest: String?)? {
        guard let data = try? Data(contentsOf: url), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["id"] as? String, !id.isEmpty else { return nil }
        return (id, json["key"] as? String)
    }
    static func boundedSegments(_ segments: [TranscriptSegment], duration: TimeInterval) -> [TranscriptSegment] {
        guard duration.isFinite, duration > 0 else { return [] }
        return segments.compactMap { segment in
            guard segment.start.isFinite, segment.end.isFinite else { return nil }
            let start = max(0, segment.start), end = min(duration, segment.end)
            return start < duration && end > start ? TranscriptSegment(start: start, end: end, text: segment.text, speaker: segment.speaker) : nil
        }
    }
    private static func audioDuration(of audio: URL) async throws -> TimeInterval {
        let duration = try await AVURLAsset(url: audio).load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: audio.path]) }
        return duration
    }
    func cacheURL(for audio: URL, multichannel: Bool) -> URL {
        ProviderCache.url(in: audio.deletingLastPathComponent(), provider: .assemblyAI, parts: [fixedLanguage.map { "fixed-language:\($0)" } ?? "code-switching-v1", audio.lastPathComponent, speechModel ?? "universal", expected.joined(separator: "+"), multichannel ? "multichannel" : "mono"])
    }
    private func post<T: Decodable>(_ path: String, contentType: String, httpBody: Data? = nil, body: CloudHTTP.Body = .none, timeout: TimeInterval? = nil, what: String, retryTransportErrors: Bool = true, as type: T.Type) async throws -> T {
        var request = URLRequest(url: Self.base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = httpBody
        request.setValue(contentType, forHTTPHeaderField: "content-type")
        if let timeout { request.timeoutInterval = timeout }
        return try http.decode(type, from: try await http.send(request, body: body, key: apiKey, what: what, retryTransportErrors: retryTransportErrors), what: what)
    }
    static func requestBody(audioURL: String, expectedLanguages: [String], speechModel: String?, multichannel: Bool = true, fixedLanguage: String? = nil) -> [String: Any] {
        var body: [String: Any] = ["audio_url": audioURL, "speaker_labels": true, "punctuate": true, "format_text": true, "language_detection": true]
        if multichannel { body["multichannel"] = true }
        if let speechModel { body["speech_model"] = speechModel }
        if let fixedLanguage {
            body["language_detection"] = false
            body["language_code"] = fixedLanguage
            return body
        }
        var detection: [String: Any] = ["code_switching": true]
        if let primary = expectedLanguages.first {
            detection["expected_languages"] = expectedLanguages
            detection["fallback_language"] = primary
        }
        body["language_detection_options"] = detection
        return body
    }
    private func poll(id: String, job: URL) async throws -> (TranscriptResponse, Data) {
        let request = URLRequest(url: Self.base.appendingPathComponent("transcript").appendingPathComponent(id))
        let deadline = Date().addingTimeInterval(timing.pollTimeout)
        var failures = 0
        while Date() < deadline {
            let data: Data
            do {
                data = try await http.send(request, key: apiKey, what: "poll", policy: .once)
                failures = 0
            } catch {
                switch error {
                case CloudHTTP.Failure.unavailable, is URLError:
                    failures += 1
                    guard failures <= timing.tolerablePollFailures else { throw error }
                    note("poll failed (\(error)) — asking again shortly")
                    try await http.sleep(min(timing.pollInterval * (1 << min(failures, 16)), timing.maxPollBackoff))
                default: throw error
                }
                continue
            }
            let decoded = try http.decode(TranscriptResponse.self, from: data, what: "poll")
            switch decoded.status {
            case "completed": return (decoded, data)
            case "error":
                try? FileManager.default.removeItem(at: job)
                throw EngineError.transcriptFailed(decoded.error ?? "unknown")
            default: try await http.sleep(timing.pollInterval)
            }
        }
        throw EngineError.timedOut
    }
    private nonisolated func note(_ message: String) { FileHandle.standardError.write(Data("assemblyai: \(message)\n".utf8)) }
    private struct TranscriptResponse: Decodable {
        struct Utterance: Decodable { let speaker: String?, text: String, start: Int, end: Int }
        let status: String, error: String?, text: String?, audio_duration: Double?, utterances: [Utterance]?
    }
}
