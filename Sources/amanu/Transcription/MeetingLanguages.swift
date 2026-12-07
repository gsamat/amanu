import FluidAudio
import Foundation

enum MeetingLanguages {
    static let pinned = ["en", "ru", "de", "fr", "es"]

    struct Choice: Equatable, Sendable {
        let code: String
        let name: String
    }

    private static let names: [String: String] = [
        "en": "English", "ru": "Русский", "de": "Deutsch", "fr": "Français", "es": "Español",
        "be": "Беларуская", "bg": "Български", "bs": "Bosanski", "cs": "Čeština", "da": "Dansk",
        "el": "Ελληνικά", "et": "Eesti", "fi": "Suomi", "hr": "Hrvatski", "hu": "Magyar",
        "it": "Italiano", "lt": "Lietuvių", "lv": "Latviešu", "mt": "Malti", "nl": "Nederlands",
        "pl": "Polski", "pt": "Português", "ro": "Română", "sk": "Slovenčina", "sl": "Slovenščina",
        "sr": "Српски", "sv": "Svenska", "uk": "Українська",
    ]

    static let menu: [Choice] = {
        let known = Language.allCases.map(\.rawValue)
        let top = pinned.compactMap { code in
            known.contains(code) ? names[code].map { Choice(code: code, name: $0) } : nil
        }
        let rest = known.filter { !pinned.contains($0) }
            .compactMap { code in names[code].map { Choice(code: code, name: $0) } }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return top + rest
    }()

    static func name(for code: String) -> String? { names[code] }

    static func expected(primary: String?) -> [String] {
        guard let raw = primary?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty, names[raw] != nil
        else { return [] }
        return raw == "en" ? [raw] : [raw, "en"]
    }

    static func pin(for expected: [String]) -> String? { expected.count == 1 ? expected.first : nil }

    static func describe(_ expected: [String]) -> String {
        let named = expected.map { names[$0] ?? $0 }
        guard let last = named.last, named.count > 1 else { return named.first ?? "any language" }
        return named.dropLast().joined(separator: ", ") + " and " + last
    }
}
