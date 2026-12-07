import Foundation

actor EngineResolver {
    struct Environment: Sendable {
        var localModels: @Sendable () -> Bool
        var supportsLocalEngine: @Sendable (_ name: String) -> Bool
        var hasKey: @Sendable (_ provider: String) -> Bool
        var reachable: @Sendable (_ provider: String) async -> Bool
        var cloudEngine: @Sendable (_ provider: String) throws -> TranscriptionEngine
        var localEngine: @Sendable (_ name: String) -> TranscriptionEngine
        static let live = Environment(
            localModels: { Platform.supportsAnyLocalEngine }, supportsLocalEngine: { Platform.supportsLocalEngine($0) },
            hasKey: { CloudService(provider: $0).key() != nil }, reachable: { await CloudService(provider: $0).reachable() },
            cloudEngine: { try EngineResolver.cloudEngine($0) }, localEngine: { EngineResolver.localEngine(named: $0) })
    }
    private let fixedEngine: TranscriptionEngine?
    let environment: Environment
    private var held: [String: TranscriptionEngine] = [:], unpreparable: [String: EnginePreparationFailed] = [:]
    private var languagePolicies: [TranscriptionLanguagePolicy]?, whisperVAD: Bool?
    init(fixed: TranscriptionEngine? = nil, environment: Environment = .live) {
        fixedEngine = fixed
        self.environment = environment
    }
    func engine(for session: URL) async throws -> TranscriptionEngine {
        if let fixedEngine { return try await hold(fixedEngine.name, fixedEngine) }
        await refreshLanguageConfiguration()
        let configured = Self.configuredEngine(for: session)
        if !Self.knownEngines.contains(configured) { warn("warning: unknown transcription engine \"\(configured)\" — choosing automatically") }
        let provider = Self.cloudProvider(configured: configured), hasKey = environment.hasKey(provider)
        var localName = Config.localEngines.contains(configured) ? configured : Config.transcriptionLocalEngine()
        if !environment.supportsLocalEngine(localName) {
            let intelDefault = Platform.defaultLocalEngine(appleSilicon: false)
            if environment.supportsLocalEngine(intelDefault) {
                warn("warning: \(localName) needs Apple Silicon — using \(intelDefault) locally")
                localName = intelDefault
            }
        }
        let localModels = environment.localModels() && environment.supportsLocalEngine(localName)
        if Config.localEngines.contains(configured), !localModels, hasKey { warn("warning: \(configured) needs Apple Silicon — transcribing with \(provider)") }
        switch Self.resolveEngine(configured: configured, hasKey: hasKey, localModels: localModels) {
        case .cloud: return try await cloud(provider)
        case .local: return try await local(localName)
        case .cloudOrLocal:
            guard await environment.reachable(provider) else {
                warn("\(provider) unreachable — transcribing locally with \(localName)")
                return try await local(localName)
            }
            do { return try await cloud(provider) } catch { return try await local(localName) }
        case .unavailable: throw EngineUnavailable.noLocalModels
        }
    }
    func localFallback() async throws -> TranscriptionEngine {
        await refreshLanguageConfiguration()
        let configured = Config.transcriptionLocalEngine()
        return try await local(environment.supportsLocalEngine(configured) ? configured : Platform.defaultLocalEngine(appleSilicon: false))
    }
    nonisolated var canFallBackLocally: Bool { environment.localModels() }
    func release() async {
        languagePolicies = nil
        whisperVAD = nil
        await clearHeld()
    }
    private func refreshLanguageConfiguration() async {
        let current = [Config.transcriptionLanguagePolicy(for: "whisper"), Config.transcriptionLanguagePolicy(for: "parakeet")], currentVAD = Config.whisperVAD()
        guard languagePolicies != current || whisperVAD != currentVAD else { return }
        languagePolicies = current
        whisperVAD = currentVAD
        await clearHeld()
    }
    private func clearHeld() async {
        let engines = held.values
        held = [:]
        unpreparable = [:]
        for engine in engines { await engine.release() }
    }
    private func cloud(_ provider: String) async throws -> TranscriptionEngine {
        if let engine = held[provider] { return engine }
        return try await hold(provider, try environment.cloudEngine(provider))
    }
    private func local(_ name: String) async throws -> TranscriptionEngine {
        if let engine = held[name] { return engine }
        for (other, engine) in held where other != name && !Self.isCloud(engine) {
            held[other] = nil
            await engine.release()
        }
        return try await hold(name, environment.localEngine(name))
    }
    private func hold(_ name: String, _ engine: TranscriptionEngine) async throws -> TranscriptionEngine {
        if let held = held[name] { return held }
        if let failed = unpreparable[name] { throw failed }
        do { try await engine.prepare() }
        catch is CancellationError { throw CancellationError() }
        catch {
            let failed = EnginePreparationFailed(engine: name, underlying: error)
            unpreparable[name] = failed
            throw failed
        }
        held[name] = engine
        return engine
    }
    private nonisolated func warn(_ message: String) { FileHandle.standardError.write(Data("\(message)\n".utf8)) }
    static let knownEngines: Set<String> = Set(["auto"]).union(Config.cloudEngines).union(Config.localEngines)
    static func configuredEngine(for session: URL) -> String { (SessionState.value(session, SessionState.Key.transcriptionEngine) as? String).flatMap { knownEngines.contains($0) ? $0 : nil } ?? Config.transcriptionEngine() }
    static func cloudProvider(configured: String) -> String { Config.cloudEngines.contains(configured) ? configured : Config.transcriptionCloudProvider() }
    static func cloudEngine(_ provider: String) throws -> TranscriptionEngine {
        switch CloudService(provider: provider) {
        case .openAI: return try OpenAITranscriptionEngine()
        case .elevenLabs: return try ElevenLabsEngine()
        case .assemblyAI: return try AssemblyAIEngine()
        }
    }
    static func localEngine(named name: String) -> TranscriptionEngine {
        switch name {
        case "whisper": return WhisperEngine()
        case "gigaam": return GigaAMEngine()
        default: return ParakeetEngine()
        }
    }
    static func isCloud(_ engine: TranscriptionEngine) -> Bool { engine.input != .perTrack }
    enum EngineChoice: Equatable { case cloud, local, cloudOrLocal, unavailable }
    static func resolveEngine(configured: String, hasKey: Bool, localModels: Bool) -> EngineChoice {
        if Config.cloudEngines.contains(configured) { return .cloud }
        if Config.localEngines.contains(configured) { return localModels ? .local : (hasKey ? .cloud : .unavailable) }
        guard hasKey else { return localModels ? .local : .unavailable }
        return localModels ? .cloudOrLocal : .cloud
    }
    enum EngineUnavailable: TranscriptionFailure, CustomStringConvertible {
        case noLocalModels
        var isPermanent: Bool { false }
        var isEnvironmental: Bool { true }
        var description: String { "local transcription needs Apple Silicon, and this Mac has no key for a cloud engine — put an AssemblyAI one in \(Config.assemblyAIKeyPath.path) or an OpenAI one in \(Config.openAIKeyPath.path), or an ElevenLabs one in \(Config.elevenLabsKeyPath.path) (chmod 600), or set ASSEMBLYAI_API_KEY / OPENAI_API_KEY / ELEVENLABS_API_KEY" }
    }
}
