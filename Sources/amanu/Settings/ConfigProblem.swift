import Foundation

extension Config {
    enum Problem: Equatable {
        case unreadable(reason: String)
        case unusable(key: String, found: String, expected: String)
        case languagePolicy(reason: String)

        var headline: String {
            switch self {
            case .unreadable: localised("config.json can't be read — transcription and summaries are waiting", "config.json не читается — расшифровка и саммари ждут")
            case .unusable, .languagePolicy: localised("config.json has a setting amanu can't use — see Settings", "в config.json есть настройка, которую amanu не может использовать, — см. настройки")
            }
        }

        var explanation: String {
            switch self {
            case .unreadable(let reason):
                localised(
                    "config.json can't be read (\(reason)). Until it is fixed, amanu keeps to the settings it last read from it — its defaults, with auto-record off, if it never could — and keeps recording, but holds transcription and summaries, sends no usage statistics, and saves no changed settings.",
                    "config.json не читается (\(reason)). Пока файл не исправлен, amanu держится настроек, прочитанных из него в последний раз (а если не смогла прочитать ни разу — настроек по умолчанию с выключенной автозаписью), и продолжает записывать, но расшифровка и саммари ждут, статистика не отправляется, а изменённые настройки не сохраняются.")
            case .unusable(let key, let found, let expected):
                localised(
                    "\(key) in config.json is \(found), which amanu can't use: it expects \(expected), so the default applies.",
                    "\(key) в config.json — \(found), а amanu ждёт там \(expected), поэтому действует значение по умолчанию.")
            case .languagePolicy(let reason):
                reason + localised(" Transcription is waiting for a valid language setting; saved audio is kept.", " Расшифровка ждёт корректного выбора языка; сохранённое аудио остаётся на месте.")
            }
        }
    }

    static func problems() -> [Problem] {
        switch file() {
        case .absent: []
        case .parsed(let json): unusableValues(in: json)
        case .unreadable(let reason): [.unreadable(reason: reason)]
        }
    }

    static func unusableValues(in json: [String: Any]) -> [Problem] {
        let entries = Dictionary(SettingsSchema.everyEntry.map { ($0.path.joined(separator: "."), $0) }, uniquingKeysWith: { first, _ in first })
        var problems: [Problem] = Key.allCases.compactMap { key in
            guard let found = value(key, in: json) else { return nil }
            if let s = found as? String, s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }
            let expected: String? = switch entries[key.rawValue]?.kind {
            case .toggle?: found as? Bool != nil ? nil : localised("true or false", "true или false")
            case .number?: found as? Double != nil ? nil : localised("a number", "число")
            case .choice(let options)?: (found as? String).map(options.contains) == true ? nil : localised("one of ", "одно из: ") + options.joined(separator: ", ")
            case .list?: found as? [String] != nil ? nil : localised("a list of strings", "список строк")
            case .text?, .multilineText?, nil: found as? String != nil ? nil : localised("a string", "строку")
            }
            return expected.map { .unusable(key: key.rawValue, found: describe(found), expected: $0) }
        }
        if case .invalid(let reason) = transcriptionLanguagePolicy(in: json) {
            problems.removeAll { if case .unusable(let k, _, _) = $0 { k == "transcription.language_mode" } else { false } }
            problems.append(.languagePolicy(reason: reason))
        }
        return problems
    }

    private static func describe(_ value: Any) -> String {
        if let s = value as? String { return "\"\(s.prefix(40))\"" }
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value], options: [.fragmentsAllowed])
        else { return "\(value)" }
        return String(String(decoding: data, as: UTF8.self).dropFirst().dropLast().prefix(40))
    }
}
