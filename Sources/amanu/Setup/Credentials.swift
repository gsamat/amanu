import Foundation

enum Credentials {
    struct Slot: Equatable {
        let path: URL, isNamedInConfig: Bool
        var isAmanus: Bool { path.standardizedFileURL.path.hasPrefix(Config.keysDir.standardizedFileURL.path + "/") }
    }

    static var openAICompatibleKeyPath: URL { Config.keysDir.appendingPathComponent("openai-compatible") }
    static func isOpenAIItself(_ baseURL: String) -> Bool { host(baseURL) == "api.openai.com" }
    private static func host(_ url: String) -> String? { URL(string: url.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() }

    static func hasTranscriptionKey(for provider: String) -> Bool {
        switch provider {
        case "openai": Config.openAIKey() != nil
        case "elevenlabs": Config.elevenLabsKey() != nil
        default: Config.assemblyAIKey() != nil
        }
    }

    static func transcriptionSlot(for provider: String, in config: [String: Any]?) -> Slot {
        switch provider {
        case "openai": slot(Config.openAIKeyFile(in: config), fallback: Config.openAIKeyPath)
        case "elevenlabs": slot(pathSetting(.elevenLabsKeyPath, in: config), fallback: Config.elevenLabsKeyPath)
        default: slot(pathSetting(.assemblyAIKeyPath, in: config), fallback: Config.assemblyAIKeyPath)
        }
    }

    static func summarySlot(for backend: String, in config: [String: Any]?) -> Slot {
        if backend == "anthropic-api" { return slot(pathSetting(.summaryKeyPath, in: config), fallback: Config.anthropicKeyPath) }
        guard isOpenAIItself(Config.summary(in: config).openAIBaseURL) else {
            return slot(pathSetting(.summaryOpenAICompatibleKeyPath, in: config), fallback: openAICompatibleKeyPath)
        }
        return pathSetting(.summaryOpenAIKeyPath, in: config).map { Slot(path: $0, isNamedInConfig: true) } ?? transcriptionSlot(for: "openai", in: config)
    }

    static func summaryOpenAIKey(in config: [String: Any]? = Config.raw()) -> String? {
        let baseURL = Config.summary(in: config).openAIBaseURL
        if isOpenAIItself(baseURL) {
            if Home.current.variable("OPENAI_API_KEY")?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false { return Config.openAIKey() }
            if let named = pathSetting(.summaryOpenAIKeyPath, in: config) { return Config.secret(at: named) }
            return Config.openAIKey()
        }
        if let named = pathSetting(.summaryOpenAICompatibleKeyPath, in: config) { return Config.secret(at: named) }
        return Config.secret(at: openAICompatibleKeyPath) ?? (OpenAICompatible.isLoopback(host(baseURL) ?? "") ? Config.openAIKey() : nil)
    }

    private static func slot(_ named: URL?, fallback: URL) -> Slot { named.map { Slot(path: $0, isNamedInConfig: true) } ?? Slot(path: fallback, isNamedInConfig: false) }
    private static func pathSetting(_ key: Config.Key, in config: [String: Any]?) -> URL? { Config.text(key, in: config).map { Home.current.expanding($0) } }

    static func writeSecret(_ value: String, to path: URL) throws {
        let dir = path.deletingLastPathComponent(), fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let temp = dir.appendingPathComponent(".\(path.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        do {
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: Data(value.utf8))
            try handle.close()
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
        guard rename(temp.path, path.path) == 0 else {
            let err = errno
            try? fm.removeItem(at: temp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }

    static func notOursToWrite(_ slot: Slot) -> String {
        let shown = Home.current.abbreviating(slot.path.path)
        return localised("your config reads this key from \(shown) — put it there yourself", "в конфиге ключ читается из \(shown) — положите его туда сами")
    }

    enum Verdict: Equatable, Sendable {
        case works, refused, unreachable, unexpected(status: Int)

        func sentence(keepingSaved saved: Bool) -> String {
            switch self {
            case .works: localised("key works", "ключ работает")
            case .refused: saved ? localised("that key was refused — the saved one is untouched", "этот ключ не приняли — сохранённый не тронут") : localised("that key was refused", "этот ключ не приняли")
            case .unreachable: localised("couldn't reach the service to check the key — nothing was saved", "не удалось связаться с сервисом, чтобы проверить ключ, — ничего не сохранено")
            case .unexpected(let status): localised("the service answered \(status) — nothing was saved; try again later", "сервис ответил \(status) — ничего не сохранено; попробуйте позже")
            }
        }
    }

    static func verdict(status: Int?, accepted: Set<Int> = [200]) -> Verdict {
        guard let status else { return .unreachable }
        return accepted.contains(status) ? .works : (status == 401 || status == 403 ? .refused : .unexpected(status: status))
    }
    static func ask(_ request: URLRequest, accepting accepted: Set<Int> = [200], session: URLSession = .shared) async -> Verdict {
        guard let (_, response) = try? await session.data(for: request) else { return .unreachable }
        return verdict(status: (response as? HTTPURLResponse)?.statusCode, accepted: accepted)
    }

    struct Check: Equatable, Sendable {
        enum Service: Equatable, Sendable { case assemblyAI, elevenLabs, anthropic, openAI(baseURL: String) }
        let service: Service, key: String

        func ask(session: URLSession = .shared) async -> Verdict {
            switch service {
            case .assemblyAI: return await Credentials.assemblyAI(key, session: session)
            case .elevenLabs: return await Credentials.elevenLabs(key, session: session)
            case .anthropic: return await SummaryKeyProbe.check(provider: .anthropic, key: key, session: session)
            case .openAI(let baseURL): return await SummaryKeyProbe.check(provider: .openAI, key: key, openAIBaseURL: baseURL, session: session)
            }
        }
    }

    static func assemblyAI(_ key: String, session: URLSession = .shared) async -> Verdict {
        var request = URLRequest(url: URL(string: "https://api.assemblyai.com/v2/transcript?limit=1")!)
        request.timeoutInterval = 15
        request.setValue(key, forHTTPHeaderField: "authorization")
        return await ask(request, session: session)
    }

    static func elevenLabs(_ key: String, session: URLSession = .shared) async -> Verdict {
        let boundary = "amanu-key-check"
        var request = URLRequest(url: URL(string: "https://api.elevenlabs.io/v1/speech-to-text")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "content-type")
        request.httpBody = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"model_id\"\r\n\r\nscribe_v2\r\n--\(boundary)--\r\n".utf8)
        return await ask(request, accepting: [422], session: session)
    }
}

enum SummaryKeyProbe {
    enum Provider { case anthropic, openAI }

    static func request(provider: Provider, key: String, openAIBaseURL: String = "https://api.openai.com/v1") -> URLRequest {
        var request = URLRequest(url: provider == .anthropic ? URL(string: "https://api.anthropic.com/v1/models?limit=1")! : OpenAICompatible.endpoint(baseURL: openAIBaseURL, path: "models") ?? URL(string: "about:blank")!)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        if provider == .anthropic {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        } else {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "authorization")
        }
        return request
    }

    static func check(provider: Provider, key: String, openAIBaseURL: String = "https://api.openai.com/v1", session: URLSession = .shared) async -> Credentials.Verdict {
        await Credentials.ask(request(provider: provider, key: key, openAIBaseURL: openAIBaseURL), session: session)
    }
}
