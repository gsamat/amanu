import AVFoundation
import FluidAudio
import Foundation

enum CheckStatus { case ok, warn(String), fail(String) }
struct Check {
    let name: String, status: CheckStatus, remediation: String?
    var explained: String? = nil
}

enum DoctorReport {
    enum StartupAction: Equatable { case proceed, setup, refuse }
    enum OllamaStatus: Equatable { case notAsked, unreachable, refused(String), running([OllamaClient.Model]) }
    struct ModelFacts {
        var claudeRuns = false, codexRuns = false, anthropicKey = false, openAIKey = false
        var openAIEndpointProblem: String?, ollama: OllamaStatus = .unreachable
    }

    private static func ok(_ name: String) -> Check { Check(name: name, status: .ok, remediation: nil) }
    private static func warn(_ name: String, _ msg: String, fix: String? = nil) -> Check { Check(name: name, status: .warn(msg), remediation: fix) }
    private static func fail(_ name: String, _ msg: String, fix: String? = nil, explained: String? = nil) -> Check { Check(name: name, status: .fail(msg), remediation: fix, explained: explained) }
    private static func evaluateRoute(_ name: String, _ route: MeetingEgress.Route?) -> Check { evaluate(name, route: route, facts: gatherFacts(for: [route]), settings: Config.summary()) }

    static func startupAction(checks: [Check], setupPending: Bool) -> StartupAction { allOK(checks) ? (setupPending ? .setup : .proceed) : (canContinueIntoSetup(checks) ? .setup : .refuse) }
    static func canContinueIntoSetup(_ checks: [Check]) -> Bool { !checks.contains { if case .fail = $0.status { $0.name != "microphone" } else { false } } }
    static func allOK(_ checks: [Check]) -> Bool { checks.allSatisfy { if case .fail = $0.status { false } else { true } } }
    static func checkSummary() -> Check { evaluateRoute("summary", MeetingEgress.route(for: .summary)) }
    static func checkSpeakerNames() -> Check? { Config.speakerNames().ownBackend == nil ? nil : (MeetingEgress.route(for: .speakerNames).map { evaluateRoute("speaker names", $0) } ?? ok("speaker names")) }
    static func checkSystemAudio() -> Check { checkSystemAudio(isBundled: Runtime.isBundled, heardAt: SetupState.systemAudioHeardAt(), now: Date()) }

    static func run(recordingsRoot: URL, includeBackendChecks: Bool = true) -> [Check] {
        let startup = [checkLiveRecording(recordingsRoot), checkConfig(), checkMicrophone(), checkSystemAudio(), checkRecordingsRoot(recordingsRoot)]
        return includeBackendChecks ? startup + [checkTranscription(), checkAutoRecord(), checkSummary()] + [checkSpeakerNames(), checkDiarization()].compactMap { $0 } : startup
    }

    static func checkLiveRecording(_ root: URL) -> Check {
        let underway = RecordingSession.inProgress(root: root), now = Date(), live = underway.filter(\.ownerIsAlive)
        if !live.isEmpty {
            let listed = live.map { s in s.started.map { "\(s.dir.lastPathComponent) (\(AppController.format(now.timeIntervalSince($0))))" } ?? "\(s.dir.lastPathComponent) (started when unknown)" }
            return warn("recording", "in progress — " + listed.joined(separator: ", "), fix: "stop it in amanu before quitting or replacing the app: the session is saved either way, but nothing is recorded until amanu runs again")
        }
        return underway.isEmpty ? ok("recording") : warn("recording", "interrupted and not yet recovered — " + underway.map(\.dir.lastPathComponent).joined(separator: ", "), fix: "start amanu: the next launch writes the meta.json that crash left unwritten and transcribes the audio")
    }

    static func checkConfig() -> Check {
        let problems = Config.problems(), path = Config.path.path
        if problems.isEmpty { return ok("config") }
        let unreadable = problems.contains { if case .unreadable = $0 { true } else { false } }
        return warn("config", problems.map(\.explanation).joined(separator: " "), fix: unreadable ? "fix \(path) by hand, or move it aside to start again from the defaults: mv \(path) \(path).broken" : "correct the values in \(path), or clear them in Settings")
    }

    static func checkAutoRecord() -> Check {
        let settings = Config.autoRecord()
        guard settings.enabled else { return ok("auto-record") }
        guard #available(macOS 14.4, *) else { return warn("auto-record", "needs macOS 14.4 for per-process mic detection — start recordings by hand") }
        let triggers = [settings.micActivity ? (settings.callApps.isEmpty ? "any app opening the mic" : "\(settings.callApps.count) known call apps") : nil, settings.calendar ? "calendar events" : nil].compactMap { $0 }
        return triggers.isEmpty
            ? warn("auto-record", "on, but every trigger is disabled", fix: "set auto_record.mic_activity or auto_record.calendar")
            : warn("auto-record", "on — will record automatically from " + triggers.joined(separator: " and "), fix: "turn it off in the menu, or set auto_record.enabled=false")
    }

    static func evaluate(_ name: String, route: MeetingEgress.Route?, facts: ModelFacts, settings: Config.SummarySettings) -> Check {
        guard let route else { return ok(name) }
        guard route.preference == "auto" || LLMBackend.names.contains(route.preference) else { return warn(name, "backend \"\(route.preference)\" is not one amanu knows — no model will be asked", fix: "set it to auto or one of " + LLMBackend.names.joined(separator: ", ")) }
        var ready: [String] = [], problems: [(String, String)] = []
        for backend in route.preference == "auto" ? LLMBackend.names : [route.preference] {
            if let p = problem(backend, facts: facts, settings: settings) { problems.append(p) } else { ready.append(backend) }
        }
        if let first = ready.first {
            let said = "via \(first)" + (ready.count > 1 ? " (then \(ready.dropFirst().joined(separator: ", ")))" : "")
            if first == "ollama" {
                if case .running(let models) = facts.ollama, SetupSelection.ollamaModel(named: settings.ollamaModel, in: models)?.isRemote == true {
                    return warn(name, said + " · \(settings.ollamaModel) is an Ollama cloud model, so the transcript leaves this machine")
                }
                return OllamaClient.isLocal(baseURL: settings.ollamaBaseURL) ? ok(name) : warn(name, said + " · the transcript goes to \(settings.ollamaBaseURL)")
            }
            return warn(name, said + " · the transcript leaves this machine")
        }
        guard route.preference != "auto", let (what, fix) = problems.first else {
            return warn(name, "no backend is ready — " + problems.map(\.0).joined(separator: "; "), fix: "paste a key in Setup, install the claude or codex CLI, or start Ollama — or set summary.enabled=false")
        }
        return warn(name, what, fix: fix)
    }

    private static func problem(_ backend: String, facts: ModelFacts, settings: Config.SummarySettings) -> (String, String)? {
        switch backend {
        case "claude-cli": facts.claudeRuns ? nil : ("the claude CLI is not installed or does not run", "install Claude Code and sign in, or choose another backend")
        case "codex-cli": facts.codexRuns ? nil : ("the codex CLI is not installed or does not run", "install Codex and sign in, or choose another backend")
        case "anthropic-api": facts.anthropicKey ? nil : ("no Anthropic key", "paste an Anthropic key in Setup")
        case "openai-api": facts.openAIEndpointProblem.map { ("the OpenAI Base URL is refused: \($0)", "fix summary.openai_base_url") } ?? (facts.openAIKey ? nil : ("no OpenAI key", "paste an OpenAI key in Setup"))
        case "ollama":
            switch facts.ollama {
            case .notAsked: ("Ollama was not asked", "run amanu doctor")
            case .refused(let why): ("the Ollama Base URL is refused: \(why)", "fix summary.ollama_base_url")
            case .unreachable: ("nothing answers at \(settings.ollamaBaseURL)", "start Ollama, or fix summary.ollama_base_url")
            case .running(let models): SetupSelection.ollamaModel(named: settings.ollamaModel, in: models) != nil ? nil : ("Ollama is running but \(settings.ollamaModel) is not pulled", "ollama pull \(settings.ollamaModel)")
            }
        default: ("\(backend) is not a backend amanu knows", "choose another backend")
        }
    }

    static func gatherFacts(for routes: [MeetingEgress.Route?]) -> ModelFacts {
        let wanted = Set(routes.compactMap { $0 }.flatMap { $0.preference == "auto" ? LLMBackend.names : [$0.preference] }), settings = Config.summary()
        var endpointProblem: String?
        do { _ = try OpenAICompatible.url(baseURL: settings.openAIBaseURL, path: "models") } catch { endpointProblem = "\(error)" }
        return ModelFacts(
            claudeRuns: wanted.contains("claude-cli") && Tooling.probe("claude")?.runs == true, codexRuns: wanted.contains("codex-cli") && Tooling.probe("codex")?.runs == true,
            anthropicKey: Config.anthropicKey() != nil, openAIKey: Credentials.summaryOpenAIKey() != nil,
            openAIEndpointProblem: endpointProblem, ollama: wanted.contains("ollama") ? ollamaStatus(baseURL: settings.ollamaBaseURL) : .notAsked)
    }

    static func ollamaStatus(baseURL: String) -> OllamaStatus {
        do { _ = try OpenAICompatible.url(baseURL: baseURL, path: "api/tags") } catch { return .refused("\(error)") }
        guard Home.current.discoversTools else { return .unreachable }
        final class Answer: @unchecked Sendable { var models: [OllamaClient.Model]? }
        let answer = Answer(), done = DispatchSemaphore(value: 0)
        Task.detached {
            answer.models = try? await OllamaClient.listModels(baseURL: baseURL)
            done.signal()
        }
        return done.wait(timeout: .now() + 5) == .success ? answer.models.map(OllamaStatus.running) ?? .unreachable : .unreachable
    }

    static func checkMicrophone() -> Check {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: ok("microphone")
        case .notDetermined: warn("microphone", "not yet requested", fix: "open Setup before a meeting; recording can also raise the prompt")
        case .denied, .restricted: fail("microphone", "denied", fix: "System Settings → Privacy & Security → Microphone → enable for amanu (or your terminal)", explained: localised("Microphone access is denied. Allow amanu in System Settings → Privacy & Security → Microphone.", "Доступ к микрофону запрещён. Разрешите его amanu в Системных настройках → Конфиденциальность и безопасность → Микрофон."))
        @unknown default: fail("microphone", "unknown state", explained: localised("macOS gave an answer amanu does not know about microphone access.", "macOS ответила про доступ к микрофону то, чего amanu не знает."))
        }
    }

    static func checkSystemAudio(isBundled: Bool, heardAt: Date?, now: Date) -> Check {
        guard isBundled else { return warn("system audio", "a bare build records SILENT system audio", fix: "run Amanu.app — `make app`, then put it in /Applications") }
        guard let heardAt, heardAt <= now else { return warn("system audio", "grant state unknowable until first use", fix: "if system.caf is silent: System Settings → Privacy & Security → System Audio Recording Only") }
        let days = max(0, Int(now.timeIntervalSince(heardAt) / (24 * 60 * 60))), recent = SetupPermissions.rememberedSystemAudio(heardAt: heardAt, now: now) == .heard
        return Check(name: "system audio", status: recent ? .ok : .warn("last successful tone test is stale"), remediation: "last successful tone test: \(days == 1 ? "1 day ago" : "\(days) days ago"); run `amanu setup` to test again")
    }

    static func checkRecordingsRoot(_ root: URL) -> Check {
        do { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) } catch {
            return fail("recordings folder", "can't create \(root.path)", fix: "check permissions on the parent directory", explained: localised("The recordings folder \(root.path) can't be created. Check the permissions on the folder it is in, or choose another in the config file.", "Не удаётся создать папку записей \(root.path). Проверьте права на папку, в которой она лежит, или укажите другую в файле настроек."))
        }
        return FileManager.default.isWritableFile(atPath: root.path) ? ok("recordings folder") : fail("recordings folder", "\(root.path) is not writable", fix: "check permissions on the directory", explained: localised("amanu can't write into the recordings folder \(root.path). Check its permissions, or choose another in the config file.", "amanu не может писать в папку записей \(root.path). Проверьте права на неё или укажите другую в файле настроек."))
    }

    static func checkTranscription() -> Check {
        guard Config.transcriptionEnabled() else { return warn("transcription", "disabled in config") }
        let configured = Config.transcriptionEngine(), provider = EngineResolver.cloudProvider(configured: configured)
        if Config.cloudEngines.contains(configured) || (configured == "auto" && cloudInfo(provider).key != nil) { return checkCloud(provider) }
        let local = Platform.resolvedLocalEngine(Config.localEngines.contains(configured) ? configured : Config.transcriptionLocalEngine())
        if configured == "parakeet", !Platform.supportsAppleSiliconModels { return warn("transcription", "parakeet needs Apple Silicon — will use local \(local) instead", fix: "switch to whisper or gigaam in Settings, or add a cloud key") }
        return switch local {
        case "whisper": checkVerifiedLocal(name: "whisper", downloaded: WhisperModelStore().bytesOnDisk > 0, sizeLabel: "~550 MB")
        case "gigaam": checkVerifiedLocal(name: "gigaam", downloaded: GigaAMModelStore().bytesOnDisk > 0, sizeLabel: "~260 MB")
        default: checkParakeet()
        }
    }

    private static func checkVerifiedLocal(name: String, downloaded: Bool, sizeLabel: String) -> Check {
        if let reason = Config.transcriptionLanguagePolicy(for: name).unsupportedReason(engine: name, model: name) { return warn("transcription", reason, fix: "choose a valid transcription.language_mode and transcription.language") }
        return downloaded ? ok("transcription") : warn("transcription", "\(name) model not downloaded (\(sizeLabel))", fix: "downloads automatically on first transcription — record a short test session while online")
    }

    private static func checkParakeet() -> Check {
        let version = ParakeetEngine.configuredVersion(), label = version == .v2 ? "v2" : "v3"
        if let reason = Config.transcriptionLanguagePolicy(for: "parakeet").unsupportedReason(engine: "parakeet", model: label) { return warn("transcription", reason, fix: "choose Auto or a different engine in Settings") }
        if version == .v2, let language = Config.transcriptionLanguageHint(), language != "en" { return warn("transcription", "parakeet v2 is English-only but language is \"\(language)\"", fix: "set transcription.model to \"v3\" — v2 won't fail on \(language), it'll return phonetic nonsense") }
        return AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: version), version: version) ? ok("transcription") : warn("transcription", "parakeet \(label) models not downloaded (~600 MB)", fix: "downloads automatically on first transcription — record a short test session while online")
    }

    static func checkDiarization() -> Check? {
        guard Config.transcriptionLocalDiarization() else { return nil }
        guard Platform.supportsAppleSiliconModels else { return warn("diarization", "local speaker diarization needs Apple Silicon — the far side stays \"them\"", fix: "edit \(Config.path.path) and set transcription.local_diarization = false") }
        return DiarizationEngine.missingModels().isEmpty ? ok("diarization") : warn("diarization", "speaker model not downloaded — the far side stays \"them\"", fix: "downloads automatically on the first transcription — record a short test session while online")
    }

    private static func checkCloud(_ provider: String) -> Check {
        let (key, keyURL) = cloudInfo(provider)
        guard key != nil else { return warn("transcription", "\(provider) engine selected but no API key — transcripts will fail", fix: "printf '%s' YOUR_KEY > \(keyURL.path) && chmod 600 \(keyURL.path)") }
        let policy = Config.transcriptionLanguagePolicy(for: provider)
        if let reason = policy.unsupportedReason(engine: provider, model: "") { return warn("transcription", reason, fix: "choose a valid transcription.language_mode and transcription.language") }
        let expected = policy.expectedLanguages
        return expected.isEmpty
            ? warn("transcription", "\(provider) · key ok · no language set (detects from any)", fix: "for a monolingual recording, choose transcription.language_mode=fixed and transcription.language (e.g. \"ru\")")
            : warn("transcription", "\(provider) · key ok · expecting \(expected.joined(separator: "+")) · audio leaves this machine")
    }

    private static func cloudInfo(_ provider: String) -> (key: String?, path: URL) {
        switch provider {
        case "openai": (Config.openAIKey(), Config.openAIKeyPath)
        case "elevenlabs": (Config.elevenLabsKey(), Config.elevenLabsKeyPath)
        default: (Config.assemblyAIKey(), Config.assemblyAIKeyPath)
        }
    }

    static func print(_ checks: [Check]) {
        for c in checks {
            let (mark, label) = switch c.status {
            case .ok: ("✓", "ok")
            case .warn(let msg): ("!", msg)
            case .fail(let msg): ("✗", msg)
            }
            Swift.print("\(mark) \(c.name): \(label)")
            if let r = c.remediation { Swift.print("    → \(r)") }
        }
    }
}
