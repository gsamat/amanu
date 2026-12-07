import Foundation

enum InterfaceLanguage: String, CaseIterable, Sendable {
    case english = "en"
    case russian = "ru"

    static let automatic = "auto"
    static var configuredValues: [String] { [automatic] + allCases.map(\.rawValue) }

    static var current: InterfaceLanguage {
        get { scoped ?? store.value }
        set {
            precondition(!Home.runsInsideTests, "a test changes the interface language with InterfaceLanguage.$scoped")
            store.value = newValue
        }
    }

    @TaskLocal static var scoped: InterfaceLanguage?

    static func adoptFromSystem() {
        current = choose(configured: Config.interfaceLanguage(), preferred: Locale.preferredLanguages)
    }

    static func choose(configured: String?, preferred: [String]) -> InterfaceLanguage {
        if let configured, configured != automatic, !configured.isEmpty {
            if let named = InterfaceLanguage(rawValue: configured) { return named }
            FileHandle.standardError.write(Data("warning: unknown interface_language \"\(configured)\" — asking the Mac instead\n".utf8))
        }
        guard let identifier = preferred.first else { return .english }
        let code = Locale(identifier: identifier).language.languageCode?.identifier
            ?? identifier.prefix(while: { $0 != "-" && $0 != "_" }).lowercased()
        return code == InterfaceLanguage.russian.rawValue ? .russian : .english
    }

    private static let store = Store()

    private final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var language: InterfaceLanguage = .english

        var value: InterfaceLanguage {
            get { lock.withLock { language } }
            set { lock.withLock { language = newValue } }
        }
    }
}

func localised(_ english: String, _ russian: String) -> String {
    InterfaceLanguage.current == .english ? english : russian
}
