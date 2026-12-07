import Foundation

enum Analytics {
    enum Event: String, CaseIterable, Sendable {
        case installed, versionSeen = "version_seen"
        case setupOpened = "setup_opened", settingsOpened = "settings_opened", setupCompleted = "setup_completed"
        case micGranted = "mic_granted", micDenied = "mic_denied"
        case systemAudioHeard = "system_audio_heard", systemAudioSilent = "system_audio_silent"
        case recordingStarted = "recording_started", recordingStartFailed = "recording_start_failed"
        case recordingFinished = "recording_finished", recordingDiscarded = "recording_discarded"
        case transcriptFinished = "transcript_finished", transcriptFallback = "transcript_fallback"
        case summaryFinished = "summary_finished", summaryBackendFailed = "summary_backend_failed"
        case speakerNamesFinished = "speaker_names_finished", speakerNamesFailed = "speaker_names_failed"
        case modelDownloadStarted = "model_download_started", modelDownloadFinished = "model_download_finished"
        case modelDownloadFailed = "model_download_failed", artifactOpened = "artifact_opened"
        case transcriptFailed = "transcript_failed", summaryFailed = "summary_failed"
        case systemTrackSilent = "system_track_silent", sessionInterrupted = "session_interrupted", settingChanged = "setting_changed"
    }
    enum Property: String, CaseIterable, Sendable {
        case trigger, surface, durationBucket = "duration_bucket", liveUsed = "live_used"
        case systemAudio = "system_audio", engine, backend, model, fallbackUsed = "fallback_used"
        case fromEngine = "from_engine", toEngine = "to_engine", component, outcome, asset, artifact
        case reason, setupVersion = "setup_version", key, value
    }
    enum Reason: String, Sendable, Equatable {
        case noNetwork = "no_network", noKey = "no_key", noModel = "no_model", usageLimit = "usage_limit"
        case audioMissing = "audio_missing", audioTooShort = "audio_too_short", refused
        case timedOut = "timed_out", httpError = "http_error", quit, unknown
    }
    enum Surface: String, Sendable { case app, cli }
    enum Outcome: String, Sendable { case deferred, gaveUp = "gave_up" }
    enum Artifact: String, Sendable { case recordingsWindow = "recordings_window", recordingsRoot = "recordings_root", sessionFolder = "session_folder" }
    enum Value: Sendable, Equatable {
        case text(String), number(Double), flag(Bool)
        var json: Any {
            switch self {
            case .text(let string): return string
            case .number(let double): return double
            case .flag(let bool): return bool
            }
        }
    }
    static func reason(for error: Error) -> Reason {
        if LLMError.isUsageLimit(error) { return .usageLimit }
        if LLMError.isSignedOut(error) { return .noKey }
        if error is CancellationError { return .quit }
        if let url = error as? URLError {
            return switch url.code {
            case .timedOut: .timedOut
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed, .secureConnectionFailed: .noNetwork
            default: .unknown
            }
        }
        if error is OpenAICompatible.EndpointError { return .refused }
        if let llm = error as? LLMError {
            return switch llm {
            case .http(let code, _): code >= 500 ? .httpError : .refused
            case .exit where llm.isTransient: .noNetwork
            case .emptyResponse, .malformedResponse, .exit: .unknown
            }
        }
        return .unknown
    }
    static func durationBucket(seconds: Double) -> Value {
        switch seconds {
        case ..<300: .text("under_5m")
        case ..<900: .text("5_15m")
        case ..<1800: .text("15_30m")
        case ..<3600: .text("30_60m")
        case ..<7200: .text("1_2h")
        default: .text("over_2h")
        }
    }
    static func start(surface: Surface) { AnalyticsSink.shared.start(surface: surface) }
    static func track(_ event: Event, _ properties: [Property: Value] = [:]) { AnalyticsSink.shared.record(event, properties) }
    static func settingChanged(path: [String], value: Any?) {
        guard let change = reportableChange(path: path, value: value) else { return }
        track(.settingChanged, [.key: .text(change.key), .value: change.value])
    }
    static func reportableChange(path: [String], value: Any?) -> (key: String, value: Value)? {
        let key = path.joined(separator: ".")
        guard let kind = AnalyticsCatalogue.reportableSettings[key] else { return nil }
        switch (kind, value) {
        case (_, .none): return (key, .text("default"))
        case (.toggle, .some(let raw)): return (raw as? Bool).map { (key, .flag($0)) }
        case (.choice(let allowed), .some(let raw)): return (raw as? String).flatMap { allowed.contains($0) ? (key, .text($0)) : nil }
        }
    }
    static func flushOnExit() { AnalyticsSink.shared.flush(waitingUpTo: 1.5) }
    static var isEnabled: Bool { AnalyticsIdentity.isEnabled() }
    static var identifier: String { AnalyticsIdentity.identifier() }
}
