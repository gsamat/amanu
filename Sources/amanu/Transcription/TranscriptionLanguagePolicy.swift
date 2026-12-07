import Foundation
import whisper

enum TranscriptionLanguagePolicy: Equatable, Sendable {
    case automatic, fixed(String), legacy(primary: String), invalid(String)
    struct ConfigurationError: TranscriptionFailure, CustomStringConvertible {
        let description: String
        var isPermanent: Bool { false }
        var isEnvironmental: Bool { true }
    }
    static func resolve(mode: String?, language: String?, legacyWhisperLanguage: String? = nil) -> Self {
        let code = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch mode {
        case "auto": return .automatic
        case "fixed":
            guard let code, validCode(code) else { return .invalid(localised("Fixed language mode requires a two-letter language code, such as ru.", "Для фиксированного режима выберите язык или укажите двухбуквенный код, например ru.")) }
            return .fixed(code)
        case nil, "":
            if let old = legacyWhisperLanguage?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !old.isEmpty, old != "auto" { return .fixed(old) }
            return code.flatMap { $0.isEmpty ? nil : Self.legacy(primary: $0) } ?? .automatic
        default: return .invalid(localised("transcription.language_mode must be auto or fixed.", "transcription.language_mode должен быть auto или fixed."))
        }
    }
    private static func validCode(_ code: String) -> Bool { code.utf8.count == 2 && code.utf8.allSatisfy { (97...122).contains($0) } && languageCodes.contains(code) }
    private static let languageCodes = Set(Locale.LanguageCode.isoLanguageCodes.map(\.identifier))
    var expectedLanguages: [String] {
        switch self {
        case .automatic, .invalid: []
        case .fixed(let code): [code]
        case .legacy(let primary): MeetingLanguages.expected(primary: primary)
        }
    }
    var fixedLanguage: String? { if case .fixed(let code) = self { code } else { nil } }
    var isLegacy: Bool { if case .legacy = self { true } else { false } }
    func unsupportedReason(engine: String, model: String) -> String? {
        if case .invalid(let reason) = self { return reason }
        guard let code = fixedLanguage else { return nil }
        return switch engine {
        case "parakeet" where !(model.contains("v2") && code == "en"): localised("This Parakeet model cannot fix the recognition language. Choose Auto or a different engine, such as Whisper.", "Эта модель Parakeet не умеет фиксировать язык распознавания. Выберите «Автоматически» или другой движок, например Whisper.")
        case "gigaam" where code != "ru": localised("GigaAM recognises Russian only.", "GigaAM распознаёт только русский язык.")
        case "whisper" where whisper_lang_id(code) < 0: localised("Whisper does not support language \(code).", "Whisper не поддерживает язык \(code).")
        default: nil
        }
    }
    func validate(engine: String, model: String) throws { if let reason = unsupportedReason(engine: engine, model: model) { throw ConfigurationError(description: reason) } }
    var explanation: String {
        switch self {
        case .automatic: localised("The engine detects the language from the audio. A saved language code is ignored in Auto mode.", "Движок определяет язык по аудио. Сохранённый код языка в автоматическом режиме не используется.")
        case .fixed(let code): localised("Recognition language: \(code). Use Auto for multilingual recordings.", "Язык распознавания: \(code). Для многоязычных записей выберите «Автоматически».")
        case .legacy(let primary): localised("Keeping the previous policy (\(MeetingLanguages.describe(MeetingLanguages.expected(primary: primary)))). Choose Auto or Fixed to replace it explicitly.", "Сохранён прежний режим (\(MeetingLanguages.describe(MeetingLanguages.expected(primary: primary)))). Чтобы изменить его, явно выберите автоматический или фиксированный режим.")
        case .invalid(let reason): reason
        }
    }
}
