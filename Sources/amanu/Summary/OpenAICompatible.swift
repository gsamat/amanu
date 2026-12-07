import Foundation

enum OpenAICompatible {
    enum EndpointError: Error, Equatable, CustomStringConvertible {
        case invalid(String)
        case insecure(host: String, baseURL: String)

        var description: String {
            switch self {
            case .invalid(let baseURL): "\"\(baseURL)\" is not an http(s) URL with a host"
            case .insecure(let host, let baseURL):
                "\(baseURL) is plain http to \(host), which would carry the meeting across the network unencrypted — use https for a server on another machine (a TLS proxy in front of Ollama will do), or an address on this Mac"
            }
        }
    }

    static func endpoint(baseURL: String, path: String) -> URL? { try? url(baseURL: baseURL, path: path) }

    static func url(baseURL: String, path: String) throws -> URL {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let parsed = URL(string: base),
              ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""),
              let host = parsed.host?.lowercased() else { throw EndpointError.invalid(baseURL) }
        guard parsed.scheme?.lowercased() == "https" || isLoopback(host) else {
            throw EndpointError.insecure(host: host, baseURL: base)
        }
        let suffix = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: base + "/" + suffix) else { throw EndpointError.invalid(baseURL) }
        return url
    }

    static func isLoopback(_ host: String) -> Bool {
        host == "localhost" || host == "127.0.0.1" || host == "::1"
    }
}
