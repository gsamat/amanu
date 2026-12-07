import Foundation

enum OllamaClient {
    struct Model: Equatable, Sendable {
        let name: String
        let bytes: Int
        let remoteModel: String?
        let remoteHost: String?

        var isRemote: Bool { remoteModel != nil || remoteHost != nil }
    }

    static let maxContext = 32_768
    static let promptLimit = 36_000
    private static let replyTokens = 4_096

    static func contextSize(system: String, prompt: String) -> Int {
        let estimate = (system.utf8.count + prompt.utf8.count) / 3 + replyTokens
        return min(maxContext, max(8_192, (estimate + 4_095) / 4_096 * 4_096))
    }

    static func chatRequest(baseURL: String, model: String, system: String, prompt: String, numContext: Int? = nil) throws -> URLRequest {
        var request = URLRequest(url: try OpenAICompatible.url(baseURL: baseURL, path: "api/chat"))
        request.httpMethod = "POST"
        request.timeoutInterval = 1_800
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model,
            "messages": [["role": "system", "content": system], ["role": "user", "content": prompt]],
            "stream": false,
            "think": false,
            "options": ["temperature": 0.2, "num_ctx": numContext ?? contextSize(system: system, prompt: prompt)],
        ])
        return request
    }

    static func response(from data: Data, statusCode: Int) throws -> String {
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (200..<300).contains(statusCode) else {
            throw LLMError.http(statusCode, json?["error"] as? String ?? String(decoding: data.prefix(400), as: UTF8.self))
        }
        guard let message = json?["message"] as? [String: Any], let content = message["content"] as? String else {
            throw LLMError.malformedResponse("ollama")
        }
        guard !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LLMError.emptyResponse("ollama")
        }
        return content
    }

    static func models(from data: Data) throws -> [Model] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = json["models"] as? [[String: Any]] else { throw LLMError.malformedResponse("ollama") }
        return rows.compactMap { row in
            guard let name = row["name"] as? String else { return nil }
            return Model(
                name: name,
                bytes: (row["size"] as? NSNumber)?.intValue ?? 0,
                remoteModel: row["remote_model"] as? String,
                remoteHost: row["remote_host"] as? String
            )
        }
    }

    static func chat(baseURL: String, model: String, system: String, prompt: String, session: URLSession = .shared) async throws -> String {
        let request = try chatRequest(baseURL: baseURL, model: model, system: system, prompt: prompt)
        let (data, response) = try await session.data(for: request)
        return try self.response(from: data, statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func listModels(baseURL: String, timeout: TimeInterval = 2, session: URLSession = .shared) async throws -> [Model] {
        var request = URLRequest(url: try OpenAICompatible.url(baseURL: baseURL, path: "api/tags"))
        request.timeoutInterval = timeout
        let (data, response) = try await session.data(for: request)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(statusCode) else {
            throw LLMError.http(statusCode, String(decoding: data.prefix(400), as: UTF8.self))
        }
        return try models(from: data)
    }

    static func isLocal(baseURL: String) -> Bool {
        (URL(string: baseURL)?.host?.lowercased()).map(OpenAICompatible.isLoopback) ?? false
    }
}
