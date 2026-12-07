import Foundation

actor TranscriptionCoordinator {
    enum Status: Sendable { case idle, transcribing(session: String, queued: Int), failed(session: String) }
    typealias EchoCancellerFactory = @Sendable () throws -> EchoCanceller
    private static var fm: FileManager { .default }
    private var queue: [URL] = [], heldBack: [URL] = [], draining = false, idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var environmentalFailureNoted = false, lastFailure: String?, statusHandler: (@Sendable (Status) -> Void)?
    private var current: TranscriptionEngine?, diarizer: DiarizationEngine?, diarizationFailure: String?
    private let engines: EngineResolver, onStop: @Sendable () -> String?, echoCanceller: EchoCancellerFactory, keepAwake: Wakefulness.Hold

    init(engine: TranscriptionEngine? = nil, onStop: @escaping @Sendable () -> String? = { Config.onStop() }, echoCanceller: @escaping EchoCancellerFactory = { try EchoCanceller() }, keepAwake: @escaping Wakefulness.Hold = Wakefulness.holdAwake) {
        engines = EngineResolver(fixed: engine)
        self.onStop = onStop
        self.echoCanceller = echoCanceller
        self.keepAwake = keepAwake
    }
    init(engines: EngineResolver, onStop: @escaping @Sendable () -> String? = { Config.onStop() }, echoCanceller: @escaping EchoCancellerFactory = { try EchoCanceller() }, keepAwake: @escaping Wakefulness.Hold = Wakefulness.holdAwake) {
        self.engines = engines
        self.onStop = onStop
        self.echoCanceller = echoCanceller
        self.keepAwake = keepAwake
    }
    func setStatusHandler(_ handler: @escaping @Sendable (Status) -> Void) { statusHandler = handler }
    func enqueue(_ sessionDir: URL) {
        requeueHeldBack()
        add(sessionDir)
        drainIfIdle()
    }
    private func requeueHeldBack() {
        guard !draining else { return }
        queue = heldBack.filter { !isQueued($0) } + queue
        heldBack = []
    }
    private func add(_ dir: URL) { if !isQueued(dir) { queue.append(dir) } }
    private func isQueued(_ dir: URL) -> Bool {
        let key = dir.standardizedFileURL.resolvingSymlinksInPath().path
        return queue.contains { $0.standardizedFileURL.resolvingSymlinksInPath().path == key }
    }
    func archiveRecordingOnly(_ dir: URL) async throws {
        try SessionClaim.acquire(dir, stage: .transcribe)
        await Task.detached(priority: .utility) { TrackCompressor.compress(sessionDir: dir) }.value
        StopHook.owe(dir)
        SessionClaim.release(dir)
        StopHook.fireIfOwed(dir, command: onStop())
    }
    func resumePending(root: URL) {
        guard Config.unreadableReason == nil else { return }
        if !Config.transcriptionEnabled() {
            Self.uncompressedRecordingOnlySessions(in: root).forEach(add)
            drainIfIdle()
            return
        }
        requeueHeldBack()
        let pending = Self.pendingSessions(in: root)
        pending.forEach(add)
        if !pending.isEmpty { FileHandle.standardError.write(Data("resuming \(pending.count) untranscribed session(s)\n".utf8)) }
        drainIfIdle()
    }
    static func uncompressedRecordingOnlySessions(in root: URL) -> [URL] {
        SessionInventory.sessionFolders(in: root).filter { dir in
            !SessionClaim.isHeld(dir) && (SessionState.value(dir, "compressed") as? Bool) != true
                && (fm.fileExists(atPath: dir.appendingPathComponent("mic.caf").path) || fm.fileExists(atPath: dir.appendingPathComponent("system.caf").path))
        }
    }
    static func pendingSessions(in root: URL) -> [URL] {
        SessionInventory.sessionFolders(in: root).filter {
            (!fm.fileExists(atPath: $0.appendingPathComponent("transcript.json").path) || TranscriptVersions.isRequested($0))
                && !TranscriptionFailurePolicy.hasGivenUp(on: $0) && !SessionClaim.isHeld($0)
        }
    }
    private func drainIfIdle() {
        guard !draining, !queue.isEmpty else { return }
        (draining, lastFailure, environmentalFailureNoted) = (true, nil, false)
        Task { await drain() }
    }
    private func drain() async {
        let release = keepAwake("amanu is transcribing a meeting")
        defer { release() }
        while !queue.isEmpty {
            let dir = queue.removeFirst()
            if !Config.transcriptionEnabled() {
                do { try await archiveRecordingOnly(dir) } catch { log(dir, "recording-only archive deferred: \(error)") }
                continue
            }
            publish(.transcribing(session: dir.lastPathComponent, queued: queue.count))
            do { try await transcribeAndAnnounce(dir) }
            catch let busy as SessionClaim.Busy { log(dir, "\(busy)") }
            catch is AlreadyTranscribed {}
            catch let held as Config.Unreadable {
                log(dir, "\(held)")
                queue.removeAll()
            } catch {
                log(dir, "transcription failed: \(error)")
                lastFailure = dir.lastPathComponent
                if TranscriptionFailurePolicy.record(error, for: dir, engine: current, notify: !environmentalFailureNoted) == .environmental {
                    environmentalFailureNoted = true
                    heldBack.append(dir)
                }
            }
        }
        await releaseEngine()
        publish(lastFailure.map { .failed(session: $0) } ?? .idle)
        draining = false
        drainIfIdle()
        guard !draining else { return }
        let waiters = idleWaiters
        idleWaiters = []
        waiters.forEach { $0.resume() }
    }
    func waitUntilIdle() async { if draining { await withCheckedContinuation { idleWaiters.append($0) } } }
    func transcribeNow(_ dir: URL, releaseWhenDone: Bool = true) async throws {
        var thrown: Error?
        do { try await transcribeAndAnnounce(dir) }
        catch is AlreadyTranscribed {}
        catch {
            let skipped = error is SessionClaim.Busy || error is Config.Unreadable
            log(dir, skipped ? "\(error)" : "transcription failed: \(error)")
            if !skipped { TranscriptionFailurePolicy.record(error, for: dir, engine: current) }
            thrown = error
        }
        if releaseWhenDone { await releaseEngine() }
        if let thrown { throw thrown }
    }
    private func transcribeAndAnnounce(_ dir: URL) async throws {
        try Config.requireReadable()
        current = nil
        var fallbackUsed = false
        let engine: TranscriptionEngine
        do { engine = try await transcribe(dir) }
        catch let done as AlreadyTranscribed { throw done }
        catch {
            guard EngineResolver.configuredEngine(for: dir) == "auto", engines.canFallBackLocally,
                  let failed = current, EngineResolver.isCloud(failed), TranscriptionFailurePolicy.looksLikeNetworkTrouble(error) else { throw error }
            log(dir, "cloud transcription failed (\(error)) — retrying locally")
            Analytics.track(.transcriptFallback, [.fromEngine: .text(failed.name), .toEngine: .text(Config.transcriptionLocalEngine()), .reason: .text(Analytics.reason(for: error).rawValue)])
            fallbackUsed = true
            engine = try await transcribe(dir, with: try await engines.localFallback())
        }
        Analytics.track(.transcriptFinished, [.engine: .text(engine.name), .model: .text(AnalyticsCatalogue.transcriptionModel(engine: engine.name, provenance: engine.model)), .fallbackUsed: .flag(fallbackUsed)])
        await PostProcessor.finish(dir)
        notifyUser(title: localised("amanu — transcript ready", "amanu — расшифровка готова"), body: dir.lastPathComponent, opening: dir)
        StopHook.fireIfOwed(dir, command: onStop())
    }
    func releaseEngine() async {
        await engines.release()
        await diarizer?.release()
        (diarizer, diarizationFailure) = (nil, nil)
    }
    private func wantsLocalDiarization(engine: TranscriptionEngine, meta: SessionMeta) -> Bool {
        Config.transcriptionLocalDiarization() && Platform.supportsAppleSiliconModels && engine.input == .perTrack && !meta.isSingleSource && meta.track(for: "them") != nil
    }
    private func preparedDiarizer(in dir: URL) async -> DiarizationEngine? {
        if let diarizer { return diarizer }
        guard diarizationFailure == nil else { return nil }
        let engine = DiarizationEngine()
        do { try await engine.prepare() } catch {
            diarizationFailure = "\(error)"
            log(dir, "local diarization unavailable — \(error); the far side stays \"them\"")
            return nil
        }
        diarizer = engine
        log(dir, "local diarization ready (\(engine.model))")
        return engine
    }
    private struct AlreadyTranscribed: Error {}
    private struct EmptyTranscript: TranscriptionFailure, CustomStringConvertible {
        var isPermanent: Bool { true }
        var description: String { "No speech was recognized; audio kept for a manual retry." }
    }
    @discardableResult
    private func transcribe(_ dir: URL, with given: TranscriptionEngine? = nil) async throws -> TranscriptionEngine {
        try SessionClaim.acquire(dir, stage: .transcribe)
        defer { SessionClaim.release(dir) }
        if Self.fm.fileExists(atPath: dir.appendingPathComponent("transcript.json").path), !TranscriptVersions.isRequested(dir) {
            log(dir, "already transcribed — nothing to do")
            throw AlreadyTranscribed()
        }
        var meta = try SessionMeta.read(from: dir), audioDirectory = dir, cleaned: OfflineEchoAudio.Result?
        let engine: TranscriptionEngine
        if let given { engine = given } else { engine = try await engines.engine(for: dir) }
        current = engine
        defer { cleaned?.removeAudio() }
        if Config.offlineEchoCancellation(), let mic = meta.track(for: "me"), let system = meta.track(for: "them") {
            if let prepared = try await cancelEcho(in: dir, mic: mic, system: system) {
                cleaned = prepared
                audioDirectory = prepared.directory
                meta = SessionMeta(tracks: [.init(file: "mic.caf", speaker: "me", offsetMs: 0, channel: nil), .init(file: "system.caf", speaker: "them", offsetMs: 0, channel: nil)], title: meta.title, attendees: meta.attendees, app: meta.app)
            }
        } else { SessionState.update(dir, with: ["audio_echo_cancellation": nil]) }
        let farSide = await wantsLocalDiarization(engine: engine, meta: meta) ? preparedDiarizer(in: dir) : nil
        var merged = try await TranscriptionInputs(session: dir, audio: audioDirectory, meta: meta, engine: engine, diarizer: farSide).segments().sorted { $0.start_ms < $1.start_ms }
        var echoFilterRan = false, echoesDropped = 0
        if engine.input != .mixed, Config.transcriptEchoFilter(), !meta.isSingleSource {
            echoFilterRan = true
            let before = merged.count
            merged = cleaned == nil ? EchoFilter.dropEchoes(merged) : EchoFilter.dropResidualEchoes(merged)
            echoesDropped = before - merged.count
            if echoesDropped > 0 { log(dir, "echo filter dropped \(echoesDropped) mic segment(s) duplicating system audio") }
        }
        if engine.input == .multichannel { merged = MultichannelSpeakerLabels.collapseSingleSides(merged) }
        guard merged.contains(where: { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { throw EmptyTranscript() }
        let created = ISO8601DateFormatter()
        created.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try TranscriptVersions.commit(Transcript(engine: engine.name, model: engine.model, created_at: created.string(from: Date()), segments: merged), to: dir)
        SessionState.update(dir, with: [StopHook.key: StopHook.owed, "transcription_input": engine.input.metadataName, "echo_filter": ["ran": echoFilterRan, "dropped_segments": echoesDropped, "mode": cleaned == nil ? "raw_audio" : "residual_exact_phrases"]])
        log(dir, "done — \(merged.count) segments")
        let keepAudio = Config.keepAudio()
        await Task.detached(priority: .utility) { TrackCompressor.settle(sessionDir: dir, keepAudio: keepAudio) }.value
        TranscriptionScratch.remove(in: dir)
        return engine
    }
    private func cancelEcho(in dir: URL, mic: SessionMeta.Track, system: SessionMeta.Track) async throws -> OfflineEchoAudio.Result? {
        let microphone = OfflineEchoAudio.Source(url: dir.appendingPathComponent(mic.file), channel: mic.channel, offsetMs: mic.offsetMs)
        let reference = OfflineEchoAudio.Source(url: dir.appendingPathComponent(system.file), channel: system.channel, offsetMs: system.offsetMs)
        let factory = echoCanceller
        log(dir, "removing acoustic echo from a microphone copy before transcription")
        let worker = Task.detached(priority: .utility) { try OfflineEchoAudio.prepare(microphone: microphone, system: reference, in: dir, cancellerFactory: factory) }
        let prepared: OfflineEchoAudio.Result
        do {
            prepared = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            try Task.checkCancellation()
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            log(dir, "echo cancellation skipped — \(error); transcribing the tracks as recorded")
            SessionState.update(dir, with: ["audio_echo_cancellation": ["processor": LocalVQEAssets.processorVersion, "skipped": "\(error)"]])
            return nil
        }
        SessionState.update(dir, with: ["audio_echo_cancellation": ["processor": LocalVQEAssets.processorVersion, "model_sha256": LocalVQEAssets.modelSHA256, "sample_rate": EchoCanceller.sampleRate, "frames": prepared.frames, "cache_directory": prepared.directory.lastPathComponent]])
        log(dir, "audio echo cancellation complete; original tracks kept")
        return prepared
    }
    private func log(_ dir: URL, _ message: String) { appendSessionLog(message, to: dir) }
    private func publish(_ status: Status) { statusHandler?(status) }
}
