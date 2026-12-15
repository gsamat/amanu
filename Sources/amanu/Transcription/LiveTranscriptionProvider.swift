import Foundation

/// Which engine powers the live transcript preview while a meeting is being
/// recorded. `local` runs NVIDIA Nemotron on Apple Silicon; the cloud options
/// stream PCM audio directly over WebSockets to each vendor's latest live
/// transcription model.
enum LiveTranscriptionProvider: String, CaseIterable, Sendable, Equatable {
    case local
    case gemini
    case openai
    case deepgram

    var isCloud: Bool { self != .local }

    var displayName: String {
        switch self {
        case .local: return localised("On this Mac", "На этом маке")
        case .gemini: return "Google Gemini"
        case .openai: return "OpenAI"
        case .deepgram: return "Deepgram"
        }
    }

    /// Compact label for the status window header while live is running.
    var liveStatusText: String {
        switch self {
        case .local: return localised("on this Mac", "на этом маке")
        case .gemini: return localised("cloud · Gemini", "облако · Gemini")
        case .openai: return localised("cloud · OpenAI", "облако · OpenAI")
        case .deepgram: return localised("cloud · Deepgram", "облако · Deepgram")
        }
    }

    var menuTitle: String {
        switch self {
        case .local:
            return localised("On this Mac (Nemotron)", "На этом маке (Nemotron)")
        case .gemini:
            return localised(
                "Google Gemini — gemini-transcribe-live-1 (cloud)",
                "Google Gemini — gemini-transcribe-live-1 (облако)")
        case .openai:
            return localised(
                "OpenAI — gpt-live-transcribe (cloud)",
                "OpenAI — gpt-live-transcribe (облако)")
        case .deepgram:
            return localised(
                "Deepgram — nova-3 / flux (cloud)",
                "Deepgram — nova-3 / flux (облако)")
        }
    }

    var defaultModel: String {
        switch self {
        case .local: return "nemotron"
        case .gemini: return "gemini-transcribe-live-1"
        case .openai: return "gpt-live-transcribe"
        case .deepgram: return "nova-3"
        }
    }

    /// Target mono 16-bit PCM sample rate required by the provider's WebSocket.
    var sampleRate: Int {
        switch self {
        case .openai: return 24_000
        case .local, .gemini, .deepgram: return 16_000
        }
    }

    var keyPageURL: String? {
        switch self {
        case .local: return nil
        case .gemini: return "https://aistudio.google.com/apikey"
        case .openai: return "https://platform.openai.com/api-keys"
        case .deepgram: return "https://console.deepgram.com/"
        }
    }

    static func available(appleSilicon: Bool = Platform.supportsLocalModels)
        -> [LiveTranscriptionProvider]
    {
        appleSilicon ? allCases : [.gemini, .openai, .deepgram]
    }

    func configuredModel(in config: [String: Any]? = Config.raw()) -> String {
        switch self {
        case .local: return defaultModel
        case .gemini: return Config.liveTranscriptionGeminiModel(in: config)
        case .openai: return Config.liveTranscriptionOpenAIModel(in: config)
        case .deepgram: return Config.liveTranscriptionDeepgramModel(in: config)
        }
    }

    func apiKey() -> String? {
        switch self {
        case .local: return nil
        case .gemini: return Config.geminiKey()
        case .openai: return Config.openAIKey()
        case .deepgram: return Config.deepgramKey()
        }
    }
}
