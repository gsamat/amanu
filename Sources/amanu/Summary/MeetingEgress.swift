import CryptoKit
import Foundation

enum MeetingEgress {
    enum Purpose: String, Sendable {
        case summary
        case speakerNames = "speaker_names"
    }

    struct Route: Equatable, Sendable {
        let preference: String
        let anthropicModel: String?
    }

    static func route(for purpose: Purpose) -> Route? {
        route(for: purpose, summary: Config.summary(), names: Config.speakerNames())
    }

    static func route(for purpose: Purpose, summary: Config.SummarySettings, names: Config.SpeakerNamesSettings) -> Route? {
        let summaryRoute = summary.enabled && summary.backend != "none"
            ? Route(preference: summary.backend, anthropicModel: summary.configuredModel) : nil
        switch purpose {
        case .summary: return summaryRoute
        case .speakerNames:
            guard names.enabled else { return nil }
            if let own = names.ownBackend {
                return own == "none" ? nil : Route(preference: own, anthropicModel: names.model ?? summary.configuredModel)
            }
            return summaryRoute.map { Route(preference: $0.preference, anthropicModel: names.model ?? $0.anthropicModel) }
        }
    }

    static func backends(for purpose: Purpose) -> [LLMBackend] {
        guard let route = route(for: purpose) else { return [] }
        return LLMBackend.available(preference: route.preference, anthropicModel: route.anthropicModel)
    }

    static func fingerprint(for purpose: Purpose) -> String? {
        guard let route = route(for: purpose) else { return nil }
        let summary = Config.summary()
        var parts = [purpose.rawValue, route.preference, route.anthropicModel ?? "-"]
        parts += LLMBackend.available(preference: route.preference, anthropicModel: route.anthropicModel)
            .map { "\($0.name)=\($0.model ?? "-")" }
        parts += [summary.openAIBaseURL, summary.ollamaBaseURL]
        parts += [Config.anthropicKey(), Credentials.summaryOpenAIKey()].map { $0.map(digest) ?? "-" }
        if purpose == .summary { parts += [summary.template, summary.language ?? "-"] }
        return String(digest(parts.joined(separator: "\u{1F}")).prefix(16))
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
