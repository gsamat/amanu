import Foundation

extension Config {
    enum Key: String, CaseIterable, Sendable {
        case recordingsDir = "recordings_dir", onStop = "on_stop"
        case transcriptionEnabled = "transcription.enabled", transcriptionEngine = "transcription.engine"
        case transcriptionLocalEngine = "transcription.local_engine", transcriptionCloud = "transcription.cloud"
        case transcriptionOpenAIModel = "transcription.openai.model", transcriptionOpenAIKeyPath = "transcription.openai.api_key_path"
        case transcriptionModel = "transcription.model", transcriptionLocalDiarization = "transcription.local_diarization"
        case transcriptionLanguage = "transcription.language", transcriptionLanguageMode = "transcription.language_mode"
        case whisperVAD = "transcription.whisper.vad", legacyWhisperLanguage = "transcription.whisper.language"
        case assemblyAIKey = "transcription.assemblyai.api_key", assemblyAIKeyPath = "transcription.assemblyai.api_key_path", assemblyAISpeechModel = "transcription.assemblyai.speech_model"
        case elevenLabsKey = "transcription.elevenlabs.api_key", elevenLabsKeyPath = "transcription.elevenlabs.api_key_path"
        case liveTranscription = "live_transcription.enabled"
        case micVoiceProcessing = "mic_voice_processing", transcriptEchoFilter = "transcript_echo_filter", offlineEchoCancellation = "offline_echo_cancellation"
        case userName = "user_name"
        case speakerNamesEnabled = "speaker_names.enabled", speakerNamesBackend = "speaker_names.backend", speakerNamesModel = "speaker_names.model"
        case autoRecordEnabled = "auto_record.enabled", autoRecordMicActivity = "auto_record.mic_activity", autoRecordCalendar = "auto_record.calendar"
        case autoRecordStartDelay = "auto_record.start_delay_seconds", autoRecordStopDelay = "auto_record.stop_delay_seconds", autoRecordMinDuration = "auto_record.min_duration_seconds"
        case autoRecordMaxDuration = "auto_record.max_duration_minutes", autoRecordSilenceStop = "auto_record.silence_stop_minutes"
        case autoRecordApps = "auto_record.apps", autoRecordAnyApp = "auto_record.any_app", autoRecordIgnoreApps = "auto_record.ignore_apps"
        case systemAudio = "system_audio", calendar, excludedCalendarIDs = "excluded_calendar_ids"
        case dockIcon = "dock_icon", menuBarIcon = "menu_bar_icon", window
        case interfaceLanguage = "interface_language", keepAudio = "keep_audio"
        case summaryEnabled = "summary.enabled", summaryBackend = "summary.backend", summaryLanguage = "summary.language", summaryModel = "summary.model"
        case summaryOllamaModel = "summary.ollama_model", summaryOpenAIModel = "summary.openai_model", summaryOpenAIBaseURL = "summary.openai_base_url"
        case summaryOpenAICompatible = "summary.openai_compatible", summaryOllamaBaseURL = "summary.ollama_base_url", summaryTemplate = "summary.template"
        case summaryKeyPath = "summary.api_key_path", summaryOpenAIKeyPath = "summary.openai_api_key_path", summaryOpenAICompatibleKeyPath = "summary.openai_compatible_api_key_path"
        case analytics

        var path: [String] { rawValue.split(separator: ".").map(String.init) }
    }

    static func value(_ key: Key, in json: [String: Any]?) -> Any? {
        key.path.reduce(json.map { $0 as Any }) { ($0 as? [String: Any])?[$1] }
    }

    static func flag(_ key: Key, in json: [String: Any]?) -> Bool { value(key, in: json) as? Bool ?? defaultFlag(key) }
    static func number(_ key: Key, in json: [String: Any]?) -> Double { value(key, in: json) as? Double ?? defaultNumber(key) }
    static func string(_ key: Key, in json: [String: Any]?) -> String { text(key, in: json) ?? defaultString(key) }
    static func text(_ key: Key, in json: [String: Any]?) -> String? {
        (value(key, in: json) as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
    }
    static func list(_ key: Key, in json: [String: Any]?) -> [String]? { value(key, in: json) as? [String] }

    static func defaultFlag(_ key: Key) -> Bool {
        if case .flag(let v)? = SettingsSchema.valueDefault(for: key) { return v }
        assertionFailure("SettingsSchema has no on/off default for \(key.rawValue)")
        return false
    }

    static func defaultNumber(_ key: Key) -> Double {
        if case .number(let v)? = SettingsSchema.valueDefault(for: key) { return v }
        assertionFailure("SettingsSchema has no numeric default for \(key.rawValue)")
        return 0
    }

    static func defaultString(_ key: Key) -> String {
        if case .string(let v)? = SettingsSchema.valueDefault(for: key) { return v }
        assertionFailure("SettingsSchema has no default value for \(key.rawValue)")
        return ""
    }
}
