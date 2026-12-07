import Foundation

enum SetupSelection {
    static func summaryBackend(choice: String, keyBackend: String) -> String? {
        switch choice {
        case "claude-cli": nil
        case "api-key": keyBackend
        default: choice
        }
    }

    static func summaryChoice(backend: String) -> String {
        switch backend {
        case "auto", "claude-cli": "claude-cli"
        case "anthropic-api", "openai-api": "api-key"
        default: backend
        }
    }

    static func ollamaModel(named name: String, in models: [OllamaClient.Model]) -> OllamaClient.Model? {
        models.first { $0.name == name }
    }
}

struct TranscriptionChoice: Equatable {
    var cloud: Bool
    var local: Bool
    var provider: String
    var localEngine: String = "parakeet"

    static func read(engine: String, cloudProvider: String, enabled: Bool, localModels: Bool, localEngine: String = "parakeet", appleSilicon: Bool = Platform.supportsAppleSiliconModels) -> TranscriptionChoice {
        let named = Config.cloudEngines.contains(engine)
        let namedLocal = Config.localEngines.contains(engine)
        let provider = named ? engine : cloudProvider
        let rawLocal = namedLocal ? engine : (Config.localEngines.contains(localEngine) ? localEngine : "parakeet")
        let selectedLocal = Platform.resolvedLocalEngine(rawLocal, appleSilicon: appleSilicon)
        guard enabled else { return TranscriptionChoice(cloud: false, local: false, provider: provider, localEngine: selectedLocal) }
        let auto = !named && !namedLocal
        return TranscriptionChoice(cloud: named || auto, local: localModels && (auto || namedLocal), provider: provider, localEngine: selectedLocal)
    }

    func needsLocalModel(downloaded: Bool) -> Bool { local && !downloaded }

    static func displayName(_ provider: String) -> String {
        switch provider {
        case "openai": "OpenAI"
        case "elevenlabs": "ElevenLabs"
        default: "AssemblyAI"
        }
    }

    static func stillPending(_ pending: String?, hasKey: (String) -> Bool) -> String? {
        pending.flatMap { hasKey($0) ? nil : $0 }
    }

    static func showsKeyField(pending: String?, replacing: String?, inForceHasKey: Bool) -> Bool {
        pending != nil || replacing != nil || !inForceHasKey
    }

    static func keyReplacementOnly(replacing: String?, pending: String?) -> Bool {
        replacing != nil && pending == nil
    }

    static func keyPrompt(pending: String?, replacing: String? = nil, inForce: String, cloudOn: Bool) -> String? {
        if pending == nil, let replacing {
            return localised("paste a new \(displayName(replacing)) key to replace the saved one", "вставьте новый ключ \(displayName(replacing)), чтобы заменить сохранённый")
        }
        guard let pending else { return nil }
        return pending == inForce || !cloudOn
            ? localised("paste a key to switch this on", "вставьте ключ, чтобы включить")
            : localised("paste a key to move to ", "вставьте ключ, чтобы перейти на ") + displayName(pending)
    }

    static func rowNeedsKey(pending: String?, cloudOn: Bool) -> Bool { pending != nil && !cloudOn }

    var updates: [(path: [String], value: Any?)] {
        guard cloud || local else { return [(["transcription", "enabled"], false)] }
        let engine: String? = cloud && local ? nil : (cloud ? provider : localEngine)
        return [
            (["transcription", "enabled"], nil),
            (["transcription", "engine"], engine),
            (["transcription", "cloud"], provider == "assemblyai" ? nil : provider),
            (["transcription", "local_engine"], localEngine == "parakeet" ? nil : localEngine),
        ]
    }
}
