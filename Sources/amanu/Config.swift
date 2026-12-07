import Foundation

enum Config {
    static var path: URL { Home.current.configFile }
    static var defaultRoot: URL { Home.current.defaultRecordings }
    static let cloudEngines: Set<String> = ["assemblyai", "openai", "elevenlabs"], localEngines: Set<String> = ["parakeet", "whisper", "gigaam"]
    static let followsSummary = "summary", didChange = Notification.Name("amanu.config.didChange")
    static var keysDir: URL { Home.current.keysDirectory }
    static var assemblyAIKeyPath: URL { keysDir.appendingPathComponent("assemblyai") }
    static var openAIKeyPath: URL { keysDir.appendingPathComponent("openai") }
    static var elevenLabsKeyPath: URL { keysDir.appendingPathComponent("elevenlabs") }
    static var anthropicKeyPath: URL { keysDir.appendingPathComponent("anthropic") }
    static var assemblyAISharedKeyPaths: [URL] { sharedKeyPaths("assemblyai") }
    static var openAISharedKeyPaths: [URL] { sharedKeyPaths("openai") }
    static var elevenLabsSharedKeyPaths: [URL] { sharedKeyPaths("elevenlabs") }
    static var anthropicSharedKeyPaths: [URL] { sharedKeyPaths("anthropic") }
    static func recordingsDir() -> URL? { text(.recordingsDir, in: load()).map { Home.current.expanding($0, isDirectory: true) } }
    static func onStop() -> String? { text(.onStop, in: load()) }
    static func transcriptionEnabled() -> Bool { flag(.transcriptionEnabled, in: load()) }
    static func transcriptionEngine() -> String { string(.transcriptionEngine, in: load()) }
    static func transcriptionLocalEngine() -> String { validatedEngine(.transcriptionLocalEngine, allowed: localEngines, label: "local") }
    static func transcriptionCloudProvider() -> String { validatedEngine(.transcriptionCloud, allowed: cloudEngines, label: "cloud") }
    static func openAITranscriptionModel() -> String { string(.transcriptionOpenAIModel, in: load()) }
    static func transcriptionModel() -> String { string(.transcriptionModel, in: load()) }
    static func transcriptionLocalDiarization() -> Bool { flag(.transcriptionLocalDiarization, in: load()) }
    static func transcriptionLanguage() -> String? { text(.transcriptionLanguage, in: load()) }
    static func transcriptionLanguageMode() -> String? { text(.transcriptionLanguageMode, in: load()) }
    static func transcriptionLanguagePolicy(for engine: String? = nil) -> TranscriptionLanguagePolicy { transcriptionLanguagePolicy(in: load(), for: engine) }
    static func whisperVAD() -> Bool { flag(.whisperVAD, in: load()) }
    static func liveTranscriptionEnabled() -> Bool { liveTranscriptionEnabled(in: load()) }
    static func liveTranscriptionEnabled(in json: [String: Any]?) -> Bool { Platform.supportsLocalModels && flag(.liveTranscription, in: json) }
    static func assemblyAISpeechModel() -> String? { text(.assemblyAISpeechModel, in: load()) }
    static func micVoiceProcessing() -> Bool { micVoiceProcessing(in: load()) }
    static func micVoiceProcessing(in config: [String: Any]?) -> Bool { flag(.micVoiceProcessing, in: config) }
    static func transcriptEchoFilter() -> Bool { flag(.transcriptEchoFilter, in: load()) }
    static func offlineEchoCancellation() -> Bool { flag(.offlineEchoCancellation, in: load()) }
    static func userName() -> String? { text(.userName, in: load())?.trimmed }
    static func systemAudioScope() -> String { string(.systemAudio, in: load()) }
    static func useCalendar() -> Bool { flag(.calendar, in: load()) }
    static func excludedCalendarIDs() -> Set<String> { Set(list(.excludedCalendarIDs, in: load()) ?? []) }
    static func dockIcon() -> Bool { flag(.dockIcon, in: load()) }
    static func menuBarIcon() -> Bool { flag(.menuBarIcon, in: load()) }
    static func showWindowAtLaunch() -> Bool { flag(.window, in: load()) }
    static func interfaceLanguage() -> String? { text(.interfaceLanguage, in: load()) }
    static func keepAudio() -> Bool { flag(.keepAudio, in: load()) }
    static func summary() -> SummarySettings { summary(in: load()) }
    static func raw() -> [String: Any] { load() ?? [:] }
    static func resolveRoot(cliOverride: String?) -> URL { cliOverride.map { Home.current.expanding($0, isDirectory: true) } ?? recordingsDir() ?? defaultRoot }

    static func transcriptionLanguagePolicy(in json: [String: Any]?, for engine: String? = nil) -> TranscriptionLanguagePolicy {
        if let raw = value(.transcriptionLanguageMode, in: json), !(raw is String) { return .invalid(localised("transcription.language_mode must be auto or fixed.", "transcription.language_mode должен быть auto или fixed.")) }
        return TranscriptionLanguagePolicy.resolve(mode: text(.transcriptionLanguageMode, in: json), language: text(.transcriptionLanguage, in: json), legacyWhisperLanguage: (engine ?? string(.transcriptionEngine, in: json)) == "whisper" ? text(.legacyWhisperLanguage, in: json) : nil)
    }
    static func transcriptionLanguageHint() -> String? {
        guard transcriptionLanguageMode() != nil else { return transcriptionLanguage() }
        return switch transcriptionLanguagePolicy() {
        case .fixed(let code): code
        case .legacy(let primary): primary
        case .automatic, .invalid: nil
        }
    }
    @discardableResult static func setTranscriptionLanguage(mode: String, language: String?) -> Bool {
        guard ["auto", "fixed"].contains(mode) else { return false }
        let code = language?.trimmed.lowercased()
        return update(changes: [(.transcriptionLanguageMode, mode), (.transcriptionLanguage, code?.isEmpty == false ? code : nil), (.legacyWhisperLanguage, nil)])
    }
    static func secret(at path: URL) -> String? { (try? String(contentsOf: path, encoding: .utf8)).flatMap { $0.trimmed.isEmpty ? nil : $0.trimmed } }
    static func assemblyAIKey() -> String? { resolveSecret(env: "ASSEMBLYAI_API_KEY", inline: .assemblyAIKey, pathKey: .assemblyAIKeyPath, own: assemblyAIKeyPath, shared: assemblyAISharedKeyPaths) }
    static func elevenLabsKey() -> String? { resolveSecret(env: "ELEVENLABS_API_KEY", inline: .elevenLabsKey, pathKey: .elevenLabsKeyPath, own: elevenLabsKeyPath, shared: elevenLabsSharedKeyPaths) }
    static func openAIKey() -> String? { resolveSecret(env: "OPENAI_API_KEY", explicitPath: openAIKeyFile(in:), own: openAIKeyPath, shared: openAISharedKeyPaths) }
    static func anthropicKey() -> String? { resolveSecret(env: "ANTHROPIC_API_KEY", explicitPath: { summary(in: $0).apiKeyPath }, own: anthropicKeyPath, shared: anthropicSharedKeyPaths) }
    static func openAIKeyFile(in json: [String: Any]?) -> URL? {
        if let own = text(.transcriptionOpenAIKeyPath, in: json) { return Home.current.expanding(own) }
        return Credentials.isOpenAIItself(summary(in: json).openAIBaseURL) ? text(.summaryOpenAIKeyPath, in: json).map { Home.current.expanding($0) } : nil
    }

    struct SpeakerNamesSettings {
        var enabled = Config.defaultFlag(.speakerNamesEnabled), backend = Config.defaultString(.speakerNamesBackend), model: String?
        var ownBackend: String? { backend == Config.followsSummary ? nil : backend }
    }
    static func speakerNames() -> SpeakerNamesSettings {
        let json = load()
        return SpeakerNamesSettings(enabled: flag(.speakerNamesEnabled, in: json), backend: string(.speakerNamesBackend, in: json), model: text(.speakerNamesModel, in: json))
    }
    struct AutoRecordSettings {
        var enabled = Config.defaultFlag(.autoRecordEnabled), micActivity = Config.defaultFlag(.autoRecordMicActivity), calendar = Config.defaultFlag(.autoRecordCalendar)
        var startDelay: TimeInterval = Config.defaultNumber(.autoRecordStartDelay), stopDelay: TimeInterval = Config.defaultNumber(.autoRecordStopDelay), minDuration: TimeInterval = Config.defaultNumber(.autoRecordMinDuration)
        var maxDuration: TimeInterval = Config.defaultNumber(.autoRecordMaxDuration) * 60, silenceStop: TimeInterval = Config.defaultNumber(.autoRecordSilenceStop) * 60
        var callApps: [String] = MicActivityMonitor.defaultCallApps, ignoreApps: [String] = []
    }
    static func autoRecord() -> AutoRecordSettings {
        let j = load()
        return AutoRecordSettings(enabled: flag(.autoRecordEnabled, in: j) && !settingsUnknown, micActivity: flag(.autoRecordMicActivity, in: j), calendar: flag(.autoRecordCalendar, in: j), startDelay: number(.autoRecordStartDelay, in: j), stopDelay: number(.autoRecordStopDelay, in: j), minDuration: number(.autoRecordMinDuration, in: j), maxDuration: number(.autoRecordMaxDuration, in: j) * 60, silenceStop: number(.autoRecordSilenceStop, in: j) * 60, callApps: flag(.autoRecordAnyApp, in: j) ? [] : (list(.autoRecordApps, in: j) ?? MicActivityMonitor.defaultCallApps), ignoreApps: list(.autoRecordIgnoreApps, in: j) ?? [])
    }
    struct SummarySettings {
        var enabled = Config.defaultFlag(.summaryEnabled), backend = Config.defaultString(.summaryBackend), openAIModel = Config.defaultString(.summaryOpenAIModel), openAIBaseURL = Config.defaultString(.summaryOpenAIBaseURL), openAICompatible = false
        var language: String?, model = Config.defaultString(.summaryModel), configuredModel: String?, ollamaModel = Config.defaultString(.summaryOllamaModel), ollamaBaseURL = Config.defaultString(.summaryOllamaBaseURL)
        var template = Config.defaultString(.summaryTemplate), apiKeyPath: URL?, ollamaConfigured = false
    }
    static func summary(in root: [String: Any]?) -> SummarySettings {
        let rawURL = string(.summaryOpenAIBaseURL, in: root).trimmed, compatible = (root?["summary"] as? [String: Any])?["openai_compatible"] as? Bool
        let openAIBaseURL = compatible.map { $0 ? (text(.summaryOpenAIBaseURL, in: root)?.trimmed ?? "") : defaultString(.summaryOpenAIBaseURL) } ?? rawURL
        return SummarySettings(enabled: flag(.summaryEnabled, in: root), backend: string(.summaryBackend, in: root), openAIModel: string(.summaryOpenAIModel, in: root), openAIBaseURL: openAIBaseURL, openAICompatible: compatible ?? !Credentials.isOpenAIItself(rawURL), language: text(.summaryLanguage, in: root), model: string(.summaryModel, in: root), configuredModel: text(.summaryModel, in: root), ollamaModel: string(.summaryOllamaModel, in: root), ollamaBaseURL: string(.summaryOllamaBaseURL, in: root).trimmed, template: string(.summaryTemplate, in: root), apiKeyPath: text(.summaryKeyPath, in: root).map { Home.current.expanding($0) }, ollamaConfigured: text(.summaryOllamaModel, in: root) != nil || text(.summaryOllamaBaseURL, in: root) != nil)
    }

    enum File { case absent, parsed([String: Any]), unreadable(reason: String) }
    static var unreadableReason: String? { if case .unreadable(let reason) = file() { reason } else { nil } }
    static var settingsUnknown: Bool { if case .unreadable = file() { remembered.last(for: path) == nil } else { false } }
    static func requireReadable() throws { if let reason = unreadableReason { throw Unreadable(reason: reason) } }
    struct Unreadable: Error, CustomStringConvertible {
        let reason: String
        var description: String { "config.json can't be read (\(reason)) — transcription and summaries wait until it can" }
    }
    static func file() -> File {
        let url = path
        func keep(_ json: [String: Any]?, _ f: File) -> File {
            remembered.keep(json, for: url)
            return f
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return keep(nil, .absent) }
        let data: Data
        do { data = try Data(contentsOf: url) } catch { return .unreadable(reason: error.localizedDescription) }
        if String(decoding: data, as: UTF8.self).trimmed.isEmpty { return keep([:], .parsed([:])) }
        do {
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .unreadable(reason: "it is not a JSON object") }
            return keep(json, .parsed(json))
        } catch { return .unreadable(reason: (error as NSError).userInfo[NSDebugDescriptionErrorKey] as? String ?? error.localizedDescription) }
    }
    @discardableResult static func update(path: [String], value: Any?) -> Bool {
        guard !path.isEmpty else { return false }
        guard let key = Key(rawValue: path.joined(separator: ".")) else {
            assertionFailure("\(path.joined(separator: ".")) is not a Config.Key")
            return false
        }
        return update(changes: [(key, value)])
    }

    private static let remembered = Remembered(), updateLock = NSLock()
    private enum WriteResult { case written, unchanged, failed }
    private final class Remembered: @unchecked Sendable {
        struct Reading { let json: [String: Any]? }
        private let lock = NSLock()
        private var readings: [String: Reading] = [:]
        func keep(_ json: [String: Any]?, for url: URL) { lock.withLock { readings[url.standardizedFileURL.path] = Reading(json: json) } }
        func last(for url: URL) -> Reading? { lock.withLock { readings[url.standardizedFileURL.path] } }
    }
    private static func warn(_ message: String) { FileHandle.standardError.write(Data(message.utf8)) }
    private static func sharedKeyPaths(_ service: String) -> [URL] { Home.current.sharedKeyFiles(for: service) }
    private static func secret(atAnyOf paths: [URL]) -> String? { paths.lazy.compactMap(secret(at:)).first }
    private static func envSecret(_ name: String) -> String? { Home.current.variable(name).flatMap { $0.trimmed.isEmpty ? nil : $0.trimmed } }
    private static func validatedEngine(_ key: Key, allowed: Set<String>, label: String) -> String {
        let configured = string(key, in: load())
        if allowed.contains(configured) { return configured }
        warn("warning: unknown \(label) engine \"\(configured)\" — using \(defaultString(key))\n")
        return defaultString(key)
    }
    private static func resolveSecret(env: String, inline: Key? = nil, pathKey: Key? = nil, explicitPath: (([String: Any]?) -> URL?)? = nil, own: URL, shared: [URL]) -> String? {
        if let v = envSecret(env) { return v }
        let json = load()
        if let inline, let s = text(inline, in: json) { return s.trimmed }
        if let p = explicitPath?(json) ?? pathKey.flatMap({ value($0, in: json) as? String }).map({ Home.current.expanding($0) }) { return secret(at: p) }
        return secret(at: own) ?? secret(atAnyOf: shared)
    }
    private static func load() -> [String: Any]? {
        switch file() {
        case .absent: return nil
        case .parsed(let json): return json
        case .unreadable(let reason):
            let last = remembered.last(for: path)
            warn("warning: \(path.path) is not valid JSON (\(reason)) — \(last != nil ? "going on with the settings last read from it" : "using defaults")\n")
            return last?.json
        }
    }
    private static func update(changes: [(Key, Any?)]) -> Bool {
        let result: WriteResult = updateLock.withLock {
            var json: [String: Any]
            switch file() {
            case .absent: json = [:]
            case .parsed(let parsed): json = parsed
            case .unreadable(let reason):
                warn("not changing \(Self.path.path): it can't be read (\(reason)), and writing it now would replace everything in it\n")
                return .failed
            }
            for (key, value) in changes { json = updated(json, path: key.path, value: value) }
            return write(json)
        }
        if result == .written {
            NotificationCenter.default.post(name: didChange, object: nil)
            for (key, value) in changes { Analytics.settingChanged(path: key.path, value: value) }
        }
        return result != .failed
    }
    private static func updated(_ object: [String: Any], path: [String], value: Any?) -> [String: Any] {
        var object = object
        guard let first = path.first else { return object }
        if path.count == 1 {
            if let value { object[first] = value } else { object.removeValue(forKey: first) }
            return object
        }
        let nested = updated(object[first] as? [String: Any] ?? [:], path: Array(path.dropFirst()), value: value)
        if nested.isEmpty { object.removeValue(forKey: first) } else { object[first] = nested }
        return object
    }
    private static func write(_ json: [String: Any]) -> WriteResult {
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys]) else { return .failed }
        if let current = try? Data(contentsOf: path), current == data { return .unchanged }
        let dir = path.deletingLastPathComponent(), temp = dir.appendingPathComponent(".config.\(UUID().uuidString).tmp")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            do {
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                try handle.write(contentsOf: data)
                try handle.close()
                guard rename(temp.path, path.path) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
            } catch {
                try? FileManager.default.removeItem(at: temp)
                throw error
            }
            return .written
        } catch {
            warn("couldn't write \(path.path): \(error)\n")
            return .failed
        }
    }
}

private extension String { var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) } }
