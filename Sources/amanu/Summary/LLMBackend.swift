import Foundation

struct LLMBackend: Sendable {
    let name: String, model: String?
    var promptLimit: Int? = nil, isUnchosenFallback = false
    let call: @Sendable (String, String) async throws -> String
    static let names = ["claude-cli", "anthropic-api", "codex-cli", "openai-api", "ollama"]

    static func available(preference: String = "auto", anthropicModel: String? = nil, openAIModel overriddenOpenAIModel: String? = nil) -> [LLMBackend] {
        if let supplied = Home.current.languageModels { return supplied(preference) }
        let settings = Config.summary()
        var candidates: [LLMBackend] = []
        if let claude = cliPath("claude") { candidates.append(LLMBackend(name: "claude-cli", model: anthropicModel) { try await run(executable: claude, arguments: claudeArguments(system: $0, model: anthropicModel), input: $1, timeout: 1800) }) }
        if let key = Config.anthropicKey() { candidates.append(anthropic(key: key, model: anthropicModel ?? settings.model)) }
        if let codex = cliPath("codex") { candidates.append(codexCLI(path: codex)) }
        if let key = Credentials.summaryOpenAIKey() { candidates.append(openAI(key: key, model: overriddenOpenAIModel ?? settings.openAIModel, baseURL: settings.openAIBaseURL)) }
        var local = LLMBackend(name: "ollama", model: settings.ollamaModel, promptLimit: OllamaClient.promptLimit) { try await OllamaClient.chat(baseURL: settings.ollamaBaseURL, model: settings.ollamaModel, system: $0, prompt: $1) }
        local.isUnchosenFallback = preference != local.name && !settings.ollamaConfigured
        candidates.append(local)
        return chain(preference: preference, from: candidates)
    }

    func failureIsTransient(_ error: Error) -> Bool { LLMError.isTransient(error) && !(isUnchosenFallback && LLMError.isUnreachable(error)) }
    static func chain(preference: String, from candidates: [LLMBackend]) -> [LLMBackend] { preference == "auto" ? candidates : candidates.filter { $0.name == preference } }
    static func cliPath(_ name: String) -> String? { Tooling.path(for: name) }
    static func claudeArguments(system: String, model: String?) -> [String] {
        ["--print", "--system-prompt", system, "--output-format", "text", "--tools", "", "--setting-sources", "", "--mcp-config", #"{"mcpServers":{}}"#, "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence"] + (model.map { ["--model", $0] } ?? [])
    }

    private static func anthropic(key: String, model: String) -> LLMBackend {
        LLMBackend(name: "anthropic-api", model: model) { system, prompt in
            let json = try await postJSON(url: URL(string: "https://api.anthropic.com/v1/messages")!, headers: ["x-api-key": key, "anthropic-version": "2023-06-01"], payload: ["model": model, "max_tokens": 8000, "system": system, "messages": [["role": "user", "content": prompt]]], backend: "anthropic-api")
            guard let content = json["content"] as? [[String: Any]] else { throw LLMError.malformedResponse("anthropic-api") }
            return content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
        }
    }
    private static func codexCLI(path: String) -> LLMBackend {
        LLMBackend(name: "codex-cli", model: nil) { system, prompt in
            let output = FileManager.default.temporaryDirectory.appendingPathComponent("amanu-codex-\(UUID().uuidString).txt")
            defer { try? FileManager.default.removeItem(at: output) }
            _ = try await run(executable: path, arguments: codexArguments(output: output), input: "\(system)\n\n\(prompt)", timeout: 1800)
            guard let text = try? String(contentsOf: output, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LLMError.emptyResponse("codex-cli") }
            return text
        }
    }
    private static func openAI(key: String, model: String, baseURL: String) -> LLMBackend {
        LLMBackend(name: "openai-api", model: model) { system, prompt in
            let json = try await postJSON(url: try OpenAICompatible.url(baseURL: baseURL, path: "chat/completions"), headers: ["authorization": "Bearer \(key)"], payload: ["model": model, "messages": [["role": "system", "content": system], ["role": "user", "content": prompt]]], backend: "openai-api")
            guard let choices = json["choices"] as? [[String: Any]], let message = choices.first?["message"] as? [String: Any], let content = message["content"] as? String else { throw LLMError.malformedResponse("openai-api") }
            return content
        }
    }

    static func codexArguments(output: URL, mcpServers: [String]? = codexMCPServers()) -> [String] {
        let extra = mcpServers.flatMap { $0.allSatisfy(isBareTOMLKey) ? $0.flatMap { ["-c", "mcp_servers.\($0).enabled=false"] } : nil } ?? ["--ignore-user-config"]
        return ["exec", "--skip-git-repo-check", "--sandbox", "read-only", "--ephemeral"] + extra + ["--output-last-message", output.path, "-"]
    }
    static func codexMCPServers() -> [String]? {
        let home = Home.current.variable("CODEX_HOME").map { Home.current.expanding($0) } ?? Home.current.url.appendingPathComponent(".codex", isDirectory: true)
        let configFile = home.appendingPathComponent("config.toml")
        guard FileManager.default.fileExists(atPath: configFile.path) else { return [] }
        return (try? String(contentsOf: configFile, encoding: .utf8)).flatMap(mcpServerNames(inTOML:))
    }
    private static func isBareTOMLKey(_ name: String) -> Bool { !name.isEmpty && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") } }

    static func mcpServerNames(inTOML text: String) -> [String]? {
        let name = #"\s*("([^"]*)"|'([^']*)'|([A-Za-z0-9_-]+))"#
        let header = try! NSRegularExpression(pattern: #"^\s*\[\s*mcp_servers\s*\."# + name), dotted = try! NSRegularExpression(pattern: #"^\s*mcp_servers\s*\."# + name), key = try! NSRegularExpression(pattern: "^" + name + #"\s*[=.]"#)
        func capture(_ regex: NSRegularExpression, in line: String) -> String? {
            guard let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
            return (2...4).lazy.compactMap { Range(match.range(at: $0), in: line) }.first.map { String(line[$0]) }
        }
        func stripComment(_ line: String) -> String {
            var quote: Character?, escaped = false, out = ""
            for ch in line {
                if let active = quote {
                    out.append(ch)
                    if active == "\"" && (escaped || ch == "\\") { escaped.toggle() } else if ch == active { quote = nil }
                } else if ch == "#" { break } else {
                    if ch == "\"" || ch == "'" { quote = ch }
                    out.append(ch)
                }
            }
            return out
        }
        var names: [String] = [], section: String?, inMultiline = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw), oddFence = (line.components(separatedBy: "\"\"\"").count + line.components(separatedBy: "'''").count) % 2 == 1
            if inMultiline {
                if oddFence { inMultiline = false }
                continue
            }
            let code = stripComment(line), trimmed = code.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if oddFence { inMultiline = true }
            if trimmed.hasPrefix("[") {
                section = trimmed
                if trimmed.filter({ !$0.isWhitespace }) == "[mcp_servers]" { continue }
                if let found = capture(header, in: code) { names.append(found) } else if trimmed.contains("mcp_servers") { return nil }
            } else if section == nil, let found = capture(dotted, in: code) {
                names.append(found)
            } else if section?.filter({ !$0.isWhitespace }) == "[mcp_servers]" {
                guard let found = capture(key, in: code) else { return nil }
                names.append(found)
            } else if code.contains("mcp_servers") && (section == nil || code.contains("{") || code.contains("mcp_servers.")) {
                return nil
            }
        }
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    private static func postJSON(url: URL, headers: [String: String], payload: [String: Any], backend: String) async throws -> [String: Any] {
        var req = URLRequest(url: url, timeoutInterval: 600)
        req.httpMethod = "POST"
        req.allHTTPHeaderFields = headers.merging(["content-type": "application/json"]) { current, _ in current }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 { throw LLMError.http(http.statusCode, String(decoding: data.prefix(400), as: UTF8.self)) }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw LLMError.malformedResponse(backend) }
        return json
    }

    static func run(executable: String, arguments: [String], input: String, timeout: TimeInterval) async throws -> String {
        let result = try await Subprocess.run(executable: executable, arguments: arguments, input: Data(input.utf8), timeout: timeout)
        guard result.status == 0 else { throw LLMError.exit(Int(result.status), failureText(stderr: result.stderr, stdout: result.stdout, input: input)) }
        return String(decoding: result.stdout, as: UTF8.self)
    }

    static func failureText(stderr: Data, stdout: Data, input: String) -> String {
        var said = String(decoding: stderr, as: UTF8.self)
        if let lastLine = input.split(separator: "\n").last(where: { !$0.allSatisfy(\.isWhitespace) })?.trimmingCharacters(in: .whitespaces), !lastLine.isEmpty {
            var searchEnd = said.endIndex
            while let match = said.range(of: lastLine, options: [.literal, .backwards], range: said.startIndex..<searchEnd) {
                let lineStart = said[..<match.lowerBound].lastIndex(of: "\n").map { said.index(after: $0) } ?? said.startIndex
                let lineEnd = said[match.upperBound...].firstIndex(of: "\n") ?? said.endIndex
                if said[lineStart..<lineEnd].trimmingCharacters(in: .whitespaces) == lastLine {
                    said = "[input]" + said[lineEnd...]
                    break
                }
                searchEnd = match.lowerBound
            }
        }
        return [tail(said, limit: 1000), tail(String(decoding: stdout, as: UTF8.self), limit: 400)].filter { !$0.isEmpty }.joined(separator: "\n")
    }
    private static func tail(_ text: String, limit: Int) -> String {
        guard text.count > limit else { return text }
        let end = text.suffix(limit)
        return end.firstIndex(of: "\n").map { "…" + end[end.index(after: $0)...] } ?? ("…" + end)
    }
}

enum LLMError: Error, CustomStringConvertible {
    case emptyResponse(String), malformedResponse(String), http(Int, String), exit(Int, String)
    var description: String {
        switch self {
        case .emptyResponse(let backend): "\(backend) returned nothing"
        case .malformedResponse(let backend): "\(backend) returned an unexpected shape"
        case .http(let code, let body): "HTTP \(code): \(body)"
        case .exit(let code, let output): "exited \(code): \(output)"
        }
    }
    var isUsageLimit: Bool {
        switch self {
        case .http(429, _): true
        case .http(_, let text), .exit(_, let text): Self.hasMarker(text, in: Self.usageLimitMarkers)
        default: false
        }
    }
    var isSignedOut: Bool {
        guard case .exit(_, let output) = self else { return false }
        return Self.hasMarker(output.split(separator: "\n").suffix(4).joined(separator: "\n"), in: Self.signedOutMarkers)
    }
    var isTransient: Bool {
        switch self {
        case .http(let code, _): code == 429 || code >= 500
        case .exit(_, let output): isUsageLimit || Self.hasMarker(output, in: Self.transientMarkers)
        case .emptyResponse, .malformedResponse: false
        }
    }

    private static let usageLimitMarkers = ["usage limit", "rate limit", "quota", "limit reached", "out of credit", "insufficient_quota", "429"]
    private static let signedOutMarkers = ["please run /login", "run codex login", "not logged in", "oauth session expired", "oauth token expired", "oauth token revoked", "access token could not be refreshed"]
    private static let unreachableMarkers = ["connection refused", "could not connect", "network is unreachable", "no route to host", "temporary failure in name resolution", "offline", "econnrefused", "enotfound", "eai_again", "ehostunreach", "enetunreach", "unable to connect", "connection error", "error sending request"]
    private static let transientMarkers = unreachableMarkers + ["dns", "timed out", "timeout", "connection reset", "service unavailable", "overloaded", "network error", "fetch failed", "etimedout", "econnreset", "socket hang up", "stream disconnected", "internal server error", "bad gateway", "gateway timeout"]
    private static let unreachableURLErrors: [URLError.Code] = [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed]
    private static let transientURLErrors = unreachableURLErrors + [.networkConnectionLost, .timedOut, .resourceUnavailable, .secureConnectionFailed]

    private static func hasMarker(_ text: String, in markers: [String]) -> Bool {
        let low = text.lowercased()
        return markers.contains { low.contains($0) }
    }
    private static func matchesTransport(_ error: Error, urlCodes: [URLError.Code], posixCodes: [Int]) -> Bool {
        if let url = error as? URLError { return urlCodes.contains(url.code) }
        let posix = error as NSError
        return posix.domain == NSPOSIXErrorDomain && posixCodes.contains(posix.code)
    }
    static func isTransient(_ error: Error) -> Bool {
        if let llm = error as? LLMError { return llm.isTransient }
        return !(error is OpenAICompatible.EndpointError) && matchesTransport(error, urlCodes: transientURLErrors, posixCodes: [50, 60, 61, 65])
    }
    static func isUsageLimit(_ error: Error) -> Bool { (error as? LLMError)?.isUsageLimit ?? false }
    static func isSignedOut(_ error: Error) -> Bool { (error as? LLMError)?.isSignedOut ?? false }
    static func isUnreachable(_ error: Error) -> Bool {
        if let llm = error as? LLMError {
            guard case .exit(_, let output) = llm else { return false }
            return hasMarker(output, in: unreachableMarkers)
        }
        return matchesTransport(error, urlCodes: unreachableURLErrors, posixCodes: [50, 61, 65])
    }
}
