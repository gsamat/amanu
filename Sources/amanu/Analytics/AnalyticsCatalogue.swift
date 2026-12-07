import Foundation

enum AnalyticsCatalogue {
    enum SettingKind: Equatable { case toggle, choice([String]) }
    static let neverReported: Set<String> = ["analytics"]
    static var reportableSettings: [String: SettingKind] {
        SettingsSchema.sections.flatMap(\.entries).reduce(into: [:]) { out, entry in
            let key = entry.path.joined(separator: ".")
            guard !neverReported.contains(key) else { return }
            switch entry.kind {
            case .toggle: out[key] = .toggle
            case .choice(let allowed): out[key] = .choice(allowed)
            case .number, .text, .multilineText, .list: break
            }
        }
    }
    enum PersonProperty: String, CaseIterable, Sendable {
        case analyticsSchemaVersion = "analytics_schema_version", appVersion = "app_version"
        case macosVersion = "macos_version", arch, interfaceLanguage = "interface_language"
        case liveTranscription = "live_transcription", speakerNames = "speaker_names"
        case autoRecord = "auto_record", transcriptionEngine = "transcription_engine"
        case transcriptionEnabled = "transcription_enabled", transcriptionCloudProvider = "transcription_cloud_provider"
        case summaryBackend = "summary_backend", summaryEnabled = "summary_enabled"
        case speakerNamesBackend = "speaker_names_backend", keepAudio = "keep_audio"
    }
    static func personProperties() -> [String: Any] {
        let os = ProcessInfo.processInfo.operatingSystemVersion, summary = Config.summary()
        var values: [PersonProperty: Any] = [
            .analyticsSchemaVersion: 2, .macosVersion: "\(os.majorVersion).\(os.minorVersion)",
            .arch: Platform.supportsLocalModels ? "arm64" : "x86_64", .interfaceLanguage: InterfaceLanguage.current.rawValue,
            .liveTranscription: Config.liveTranscriptionEnabled(), .speakerNames: Config.speakerNames().enabled,
            .autoRecord: autoRecordShape(Config.autoRecord()), .transcriptionEngine: Config.transcriptionEngine(),
            .transcriptionEnabled: Config.transcriptionEnabled(), .transcriptionCloudProvider: Config.transcriptionCloudProvider(),
            .summaryBackend: summary.backend, .summaryEnabled: summary.enabled,
            .speakerNamesBackend: MeetingEgress.route(for: .speakerNames)?.preference ?? "none", .keepAudio: Config.keepAudio(),
        ]
        if let version = appVersion() { values[.appVersion] = version }
        return sanitized(Dictionary(uniqueKeysWithValues: values.map { ($0.key.rawValue, $0.value) }))
    }
    static func sanitized(_ properties: [String: Any]) -> [String: Any] {
        var result = properties
        let engines = ["auto"] + Array(Config.localEngines.union(Config.cloudEngines)).sorted()
        let backends = ["auto", "claude-cli", "codex-cli", "anthropic-api", "openai-api", "ollama", "none"]
        let allowed = [
            "engine": engines, "from_engine": engines, "to_engine": engines, "transcription_engine": engines,
            "backend": backends, "summary_backend": backends, "speaker_names_backend": backends,
            "transcription_cloud_provider": ["assemblyai", "openai", "elevenlabs"],
            "trigger": ["manual", "mic-activity", "calendar"],
            "model": ["parakeet-v3", "parakeet-v2", "gpt-4o-transcribe-diarize", "universal", "scribe_v2", "whisper-large-v3-turbo", "gigaam-v3", "default", "claude-opus-5", "gpt-5", "qwen3:8b", "custom", "custom-local", "unknown"],
        ]
        for (key, choices) in allowed where result[key] != nil {
            if let value = result[key] as? String, choices.contains(value) { continue }
            result[key] = "custom"
        }
        return result
    }
    static func autoRecordShape(_ settings: Config.AutoRecordSettings) -> String {
        guard settings.enabled else { return "off" }
        return switch (settings.micActivity, settings.calendar) {
        case (true, true): "mic_and_calendar"
        case (true, false): "mic"
        case (false, true): "calendar"
        case (false, false): "off"
        }
    }
    static func transcriptionModel(engine: String, provenance: String) -> String {
        switch engine {
        case "parakeet": provenance.contains("0.6b-v3") ? "parakeet-v3" : provenance.contains("0.6b-v2") ? "parakeet-v2" : "custom"
        case "openai": provenance == "gpt-4o-transcribe-diarize" ? "gpt-4o-transcribe-diarize" : "custom"
        case "assemblyai": (provenance.components(separatedBy: " · ").first ?? provenance) == "universal" ? "universal" : "custom"
        case "elevenlabs": provenance == "scribe_v2" ? "scribe_v2" : "custom"
        case "whisper": provenance == WhisperModelStore.defaultManifest.id ? "whisper-large-v3-turbo" : "custom"
        case "gigaam": provenance == GigaAMModelStore.defaultManifest.id ? "gigaam-v3" : "custom"
        default: "unknown"
        }
    }
    static func summaryModel(backend: String, model: String?) -> String {
        switch backend {
        case "claude-cli": "default"
        case "codex-cli": model.map { $0 == "gpt-5" ? "gpt-5" : "custom" } ?? "default"
        case "anthropic-api": model == "claude-opus-5" ? "claude-opus-5" : "custom"
        case "openai-api": model == "gpt-5" ? "gpt-5" : "custom"
        case "ollama": model == "qwen3:8b" ? "qwen3:8b" : "custom-local"
        default: "unknown"
        }
    }
    static func appVersion() -> String? { Runtime.appBundle?.infoDictionary?["CFBundleShortVersionString"] as? String }
}
