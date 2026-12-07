import CryptoKit
import Foundation

enum CloudService: String, CaseIterable, Sendable {
    case assemblyAI = "assemblyai", openAI = "openai", elevenLabs = "elevenlabs"
    init(provider: String) { self = CloudService(rawValue: provider) ?? .assemblyAI }
    func key() -> String? { self == .assemblyAI ? Config.assemblyAIKey() : self == .openAI ? Config.openAIKey() : Config.elevenLabsKey() }
    func authorize(_ request: inout URLRequest, key: String) { request.setValue(self == .openAI ? "Bearer \(key)" : key, forHTTPHeaderField: self == .elevenLabs ? "xi-api-key" : "authorization") }
    var probeURL: URL { URL(string: self == .assemblyAI ? "https://api.assemblyai.com/v2/transcript" : self == .openAI ? "https://api.openai.com/v1/models" : "https://api.elevenlabs.io/v1/user")! }
    func reachable(session: URLSession = .shared) async -> Bool {
        var request = URLRequest(url: probeURL)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 5
        return (try? await session.data(for: request)) != nil
    }
}

struct CloudHTTP: Sendable {
    struct RetryPolicy: Sendable {
        var attempts: Int, baseDelay: Duration, maxDelay: Duration
        static let standard = RetryPolicy(attempts: 4, baseDelay: .seconds(2), maxDelay: .seconds(300))
        static let once = RetryPolicy(attempts: 1, baseDelay: .zero, maxDelay: .zero)
    }
    enum Failure: TranscriptionFailure, CustomStringConvertible, Equatable {
        case unauthorized(service: String, what: String, status: Int, body: String), rejected(service: String, what: String, status: Int, body: String)
        case unavailable(service: String, what: String, status: Int, body: String), malformed(service: String, what: String, body: String)
        var status: Int? {
            switch self {
            case .unauthorized(_, _, let status, _), .rejected(_, _, let status, _), .unavailable(_, _, let status, _): status
            case .malformed: nil
            }
        }
        var isPermanent: Bool { if case .rejected = self { true } else { false } }
        var isEnvironmental: Bool { if case .unauthorized = self { true } else { false } }
        var description: String {
            switch self {
            case .unauthorized(let s, let w, let code, let body): "\(s) \(w) refused the API key: HTTP \(code) \(body.prefix(400))"
            case .rejected(let s, let w, let code, let body): "\(s) \(w) was rejected: HTTP \(code) \(body.prefix(400))"
            case .unavailable(let s, let w, let code, let body): "\(s) \(w) failed: HTTP \(code) \(body.prefix(400))"
            case .malformed(let s, let w, let body): "\(s) \(w) returned a body amanu can't read: \(body.prefix(400))"
            }
        }
    }
    enum Body: Sendable { case none, data(Data), file(URL) }
    enum Classification: Equatable { case success, unauthorized, rejected, retryable }
    private static let mimeTypes = ["m4a": "audio/mp4", "mp4": "audio/mp4", "wav": "audio/wav", "mp3": "audio/mpeg", "flac": "audio/flac", "aiff": "audio/aiff", "aif": "audio/aiff"]
    let service: CloudService, session: URLSession, retry: RetryPolicy, sleep: @Sendable (Duration) async throws -> Void
    init(service: CloudService, session: URLSession = .shared, retry: RetryPolicy = .standard, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.service = service
        self.session = session
        self.retry = retry
        self.sleep = sleep
    }
    func send(_ request: URLRequest, body: Body = .none, key: String, what: String, retryTransportErrors: Bool = true, policy: RetryPolicy? = nil) async throws -> Data {
        let policy = policy ?? retry
        var request = request, attempt = 0
        service.authorize(&request, key: key)
        while true {
            attempt += 1
            let (data, response): (Data, URLResponse)
            do {
                switch body {
                case .none: (data, response) = try await session.data(for: request)
                case .data(let bytes): (data, response) = try await session.upload(for: request, from: bytes)
                case .file(let url): (data, response) = try await session.upload(for: request, fromFile: url)
                }
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                guard retryTransportErrors, attempt < policy.attempts, Self.isTransient(error) else { throw error }
                try await sleep(Self.backoff(attempt: attempt, policy: policy))
                continue
            }
            guard let http = response as? HTTPURLResponse else { return data }
            let code = http.statusCode, text = String(decoding: data.prefix(2000), as: UTF8.self)
            switch Self.classify(status: code) {
            case .success: return data
            case .unauthorized: throw Failure.unauthorized(service: service.rawValue, what: what, status: code, body: text)
            case .rejected: throw Failure.rejected(service: service.rawValue, what: what, status: code, body: text)
            case .retryable:
                guard attempt < policy.attempts else { throw Failure.unavailable(service: service.rawValue, what: what, status: code, body: text) }
                try await sleep(min(Self.retryAfter(http) ?? Self.backoff(attempt: attempt, policy: policy), policy.maxDelay))
            }
        }
    }
    func decode<T: Decodable>(_ type: T.Type, from data: Data, what: String) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) } catch { throw Failure.malformed(service: service.rawValue, what: what, body: String(decoding: data.prefix(400), as: UTF8.self)) }
    }
    static func classify(status: Int) -> Classification {
        switch status {
        case 200..<300: .success
        case 401, 403: .unauthorized
        case 408, 425, 429, 500..<600: .retryable
        default: .rejected
        }
    }
    static func retryAfter(_ response: HTTPURLResponse, now: Date = Date()) -> Duration? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        let seconds: TimeInterval
        if let raw = Double(value), raw.isFinite, raw >= 0 { seconds = raw }
        else {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "GMT")
            f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            guard let delta = f.date(from: value).map({ max(0, $0.timeIntervalSince(now)) }), delta.isFinite else { return nil }
            seconds = delta
        }
        return .milliseconds(Int(min(seconds, 86_400.0 * 365.0) * 1000))
    }
    static func backoff(attempt: Int, policy: RetryPolicy) -> Duration { min(policy.baseDelay * (1 << min(max(0, attempt - 1), 16)), policy.maxDelay) }
    static func isTransient(_ error: Error) -> Bool { (error as? URLError).map { [.timedOut, .networkConnectionLost, .cannotConnectToHost, .badServerResponse].contains($0.code) } ?? false }
    static func writeMultipart(fields: [(String, String)], file: URL, boundary: String, to destination: URL) throws {
        FileManager.default.createFile(atPath: destination.path, contents: nil)
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        func write(_ string: String) throws { try output.write(contentsOf: Data(string.utf8)) }
        for (name, value) in fields { try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n") }
        try write("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(file.lastPathComponent)\"\r\nContent-Type: \(contentType(for: file))\r\n\r\n")
        let source = try FileHandle(forReadingFrom: file)
        defer { try? source.close() }
        while let chunk = try source.read(upToCount: 1 << 20), !chunk.isEmpty { try output.write(contentsOf: chunk) }
        try write("\r\n--\(boundary)--\r\n")
    }
    static func contentType(for file: URL) -> String { mimeTypes[file.pathExtension.lowercased()] ?? "application/octet-stream" }
    func sendMultipart(to url: URL, fields: [(String, String)], file: URL, key: String, what: String, timeout: TimeInterval, retryTransportErrors: Bool = false) async throws -> Data {
        let boundary = "amanu.\(UUID().uuidString)", body = FileManager.default.temporaryDirectory.appendingPathComponent("amanu-\(service.rawValue)-\(UUID().uuidString).multipart")
        defer { try? FileManager.default.removeItem(at: body) }
        try Self.writeMultipart(fields: fields, file: file, boundary: boundary, to: body)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "content-type")
        request.timeoutInterval = timeout
        return try await send(request, body: .file(body), key: key, what: what, retryTransportErrors: retryTransportErrors)
    }
}

enum ProviderCache {
    static let providers = CloudService.allCases.map(\.rawValue)
    static func url(in dir: URL, provider: CloudService, parts: [String], suffix: String? = nil) -> URL { dir.appendingPathComponent(["transcript", provider.rawValue, digest(parts), suffix].compactMap { $0 }.joined(separator: ".") + ".json") }
    static func digest(_ parts: [String]) -> String { SHA256.hash(data: Data(parts.joined(separator: "\u{1f}").utf8)).prefix(8).map { String(format: "%02x", $0) }.joined() }
    static func files(in dir: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { name in name.hasSuffix(".json") && providers.contains { name.hasPrefix("transcript.\($0).") } }.sorted().map { dir.appendingPathComponent($0) }
    }
}
