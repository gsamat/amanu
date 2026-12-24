@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import os.lock

/// Runs the optional low-latency transcript beside the durable recorder. The
/// two speakers get independent streaming state while sharing the heavyweight
/// CoreML model bundle.
actor LiveTranscriptionCoordinator {
    private struct AudioPacket: @unchecked Sendable {
        var buffer: AVAudioPCMBuffer
    }

    enum Status: Sendable, Equatable {
        case idle
        case paused
        case loading
        case live
        case modelMissing
        case overloaded
        case error(String)
    }

    struct Snapshot: Sendable {
        let isRecording: Bool
        let isEnabled: Bool
        let entries: [LiveTranscriptState.Entry]
        let status: Status
        let provider: LiveTranscriptionProvider

        init(
            isRecording: Bool,
            isEnabled: Bool,
            entries: [LiveTranscriptState.Entry],
            status: Status,
            provider: LiveTranscriptionProvider = .local
        ) {
            self.isRecording = isRecording
            self.isEnabled = isEnabled
            self.entries = entries
            self.status = status
            self.provider = provider
        }
    }

    struct SessionSinks: Sendable {
        let mic: LiveAudioBufferRelay.Sink
        let system: LiveAudioBufferRelay.Sink
    }

    private enum Source: Sendable, Hashable {
        case mic
        case system

        var speaker: LiveTranscriptState.Speaker {
            self == .mic ? .you : .them
        }
    }

    private let modelStore: LiveTranscriptionModelStore
    private let webSocketFactory: LiveWebSocketFactory
    private var transcript = LiveTranscriptState()
    private var status: Status = .idle
    private var activeProvider: LiveTranscriptionProvider = .local
    private var isRecording = false
    private var isFinishing = false
    private var startedAt = Date()
    private var update: (@Sendable (Snapshot) -> Void)?
    /// Handing the recorders their sinks is deferred until the model is
    /// actually consuming audio — see `startPipeline`.
    private var attach: (@Sendable (SessionSinks?) -> Void)?
    private var pendingSinks: SessionSinks?
    private var drops: [Date] = []
    /// The engine reports one running transcript per speaker and never says
    /// where an utterance ended, so the pause is what ends it here.
    private var partials = CumulativePartials()
    private var silentSeconds: [Source: Double] = [:]
    private var pendingCloudCommit: Set<Source> = []
    /// Set by the engine's callback the moment it decodes something, and read
    /// by the consumer that fed it. Both run outside this actor, and a hop
    /// through it would arrive after the audio it belongs to had been counted.
    private var decodedSomething: [Source: OSAllocatedUnfairLock<Bool>] = [:]
    /// Bumped after each `manager.finish()` completes so callbacks captured
    /// before the commit keep trimming against `partials.closed`, while fresh
    /// callbacks from the reset engine clear the closed prefix.
    private var commitGeneration: [Source: OSAllocatedUnfairLock<Int>] = [:]
    private var appliedGeneration: [Source: Int] = [:]

    private var loadTask: Task<Void, Never>?
    private var consumerTasks: [Task<Void, Never>] = []
    private var continuations: [AsyncStream<AudioPacket>.Continuation] = []
    private var managers: [Source: StreamingNemotronMultilingualAsrManager] = [:]
    private var cloudStreams: [Source: CloudLiveStream] = [:]
    private var connectingCloudStreams: [CloudLiveStream] = []
    private var sharedModels: SharedNemotronMultilingualModels?
    private var sharedModelsVariant: URL?

    init(
        modelStore: LiveTranscriptionModelStore = .init(),
        webSocketFactory: @escaping LiveWebSocketFactory = URLSessionLiveWebSocket.make
    ) {
        self.modelStore = modelStore
        self.webSocketFactory = webSocketFactory
    }

    var snapshot: Snapshot {
        Snapshot(
            isRecording: isRecording,
            isEnabled: transcript.isEnabled,
            entries: LiveEchoFilter.visibleEntries(transcript.entries),
            status: status,
            provider: activeProvider
        )
    }

    func beginRecording(
        enabled: Bool,
        language: String,
        provider: LiveTranscriptionProvider = .local,
        model: String? = nil,
        apiKey: String? = nil,
        update: @escaping @Sendable (Snapshot) -> Void,
        attach: @escaping @Sendable (SessionSinks?) -> Void
    ) {
        stopPipeline(releaseSharedModels: true)
        self.update = update
        self.attach = attach
        activeProvider = provider
        startedAt = Date()
        isRecording = true
        isFinishing = false
        status = enabled ? .loading : .paused
        let epoch = transcript.beginRecording(enabled: enabled)
        publish()
        guard enabled else { return }
        startPipeline(language: language, provider: provider, model: model, apiKey: apiKey, epoch: epoch)
    }

    /// The caller detaches the old sinks before calling this, so no audio can
    /// enter a closing epoch; new sinks arrive through `attach` once the model
    /// is loaded and consuming.
    func setEnabled(
        _ enabled: Bool,
        language: String,
        provider: LiveTranscriptionProvider = .local,
        model: String? = nil,
        apiKey: String? = nil
    ) {
        guard isRecording, !isFinishing else { return }
        let providerChanged = provider != activeProvider
        stopPipeline(releaseSharedModels: providerChanged && provider != .local)
        activeProvider = provider
        let epoch: Int
        if enabled && transcript.isEnabled {
            epoch = transcript.restartEpoch()
        } else {
            epoch = transcript.setEnabled(enabled)
        }
        status = enabled ? .loading : .paused
        publish()
        guard enabled else { return }
        startPipeline(language: language, provider: provider, model: model, apiKey: apiKey, epoch: epoch)
    }

    func finishRecording() async {
        // Stop feeding new audio immediately and block concurrent toggles while
        // draining any active cloud streams for up to 800 ms so trailing words
        // land in the preview without stalling Stop on a bad network.
        isFinishing = true
        let finishEpoch = transcript.epoch
        pendingSinks = nil
        attach?(nil)
        let activeCloud = Array(cloudStreams.values)
        let inFlightCloud = connectingCloudStreams
        cloudStreams.removeAll(keepingCapacity: false)
        connectingCloudStreams.removeAll(keepingCapacity: false)

        let oldLoad = loadTask
        oldLoad?.cancel()
        loadTask = nil
        continuations.forEach { $0.finish() }
        continuations.removeAll(keepingCapacity: false)
        let oldConsumers = consumerTasks
        consumerTasks.forEach { $0.cancel() }
        consumerTasks.removeAll(keepingCapacity: false)
        let oldManagers = Array(managers.values)
        managers.removeAll(keepingCapacity: false)

        for stream in inFlightCloud { await stream.close() }
        if !activeCloud.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for stream in activeCloud {
                    group.addTask { await stream.drainAndClose() }
                }
            }
        }

        // Only finish the session if a fresh `beginRecording` did not start
        // during the bounded drain suspension.
        if isFinishing, transcript.epoch == finishEpoch {
            isFinishing = false
            transcript.finishRecording()
            isRecording = false
            status = .idle
            publish()
            update = nil
            attach = nil
        }

        await oldLoad?.value
        for task in oldConsumers { await task.value }
        for manager in oldManagers { await manager.cleanup() }
        if !isRecording {
            sharedModels = nil
            sharedModelsVariant = nil
        }
    }

    /// Builds the queues and their sinks but does not hand the sinks over.
    ///
    /// Loading Nemotron takes several seconds, and audio pushed into a queue
    /// nobody is reading yet fills five seconds of buffer and then overflows —
    /// which used to be reported as "your Mac couldn't keep up" before a
    /// single word had been transcribed. The recorders start feeding the
    /// queues at the moment the model starts consuming them, and not before.
    private func startPipeline(
        language: String,
        provider: LiveTranscriptionProvider,
        model: String?,
        apiKey: String?,
        epoch: Int
    ) {
        let localLanguage = LiveTranscriptionLanguage.prompt(for: language)
        if provider == .local, !modelStore.isReady(language: localLanguage) {
            status = .modelMissing
            publish()
            return
        }
        if provider.isCloud, let reason = Config.unreadableReason {
            fail(Config.Unreadable(reason: reason).description, epoch: epoch)
            return
        }
        let resolvedKey = provider.isCloud ? (apiKey ?? provider.apiKey()) : nil
        if provider.isCloud, (resolvedKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            fail(CloudLiveError.missingAPIKey(provider).localizedDescription, epoch: epoch)
            return
        }
        drops.removeAll(keepingCapacity: true)
        partials.reset()
        silentSeconds.removeAll(keepingCapacity: true)
        pendingCloudCommit.removeAll(keepingCapacity: true)
        decodedSomething = [
            .mic: .init(initialState: false),
            .system: .init(initialState: false),
        ]
        commitGeneration = [
            .mic: .init(initialState: 0),
            .system: .init(initialState: 0),
        ]
        appliedGeneration = [.mic: 0, .system: 0]

        let micPair = AsyncStream<AudioPacket>.makeStream(
            bufferingPolicy: .bufferingOldest(48))
        let systemPair = AsyncStream<AudioPacket>.makeStream(
            bufferingPolicy: .bufferingOldest(48))
        continuations = [micPair.continuation, systemPair.continuation]

        pendingSinks = SessionSinks(
            mic: makeSink(continuation: micPair.continuation, epoch: epoch),
            system: makeSink(continuation: systemPair.continuation, epoch: epoch))
        let resolvedModel = model ?? provider.configuredModel()
        loadTask = Task { [weak self] in
            guard let self else { return }
            if provider == .local {
                await self.loadAndConsume(
                    mic: micPair.stream,
                    system: systemPair.stream,
                    language: localLanguage,
                    epoch: epoch
                )
            } else {
                await self.connectAndConsumeCloud(
                    mic: micPair.stream,
                    system: systemPair.stream,
                    provider: provider,
                    model: resolvedModel,
                    apiKey: resolvedKey ?? "",
                    language: language,
                    epoch: epoch
                )
            }
        }
    }

    nonisolated private func makeSink(
        continuation: AsyncStream<AudioPacket>.Continuation,
        epoch: Int
    ) -> LiveAudioBufferRelay.Sink {
        { [weak self] buffer in
            switch continuation.yield(AudioPacket(buffer: buffer)) {
            case .enqueued:
                break
            case .dropped:
                Task { await self?.pipelineOverloaded(epoch: epoch) }
            case .terminated:
                break
            @unknown default:
                break
            }
        }
    }

    private func loadAndConsume(
        mic: AsyncStream<AudioPacket>,
        system: AsyncStream<AudioPacket>,
        language: String,
        epoch: Int
    ) async {
        do {
            let variant = modelStore.variantDirectory(language: language)
            let shared: SharedNemotronMultilingualModels
            if let sharedModels, sharedModelsVariant == variant {
                shared = sharedModels
            } else {
                shared = try await StreamingNemotronMultilingualAsrManager.preloadShared(
                    from: variant)
            }
            guard transcript.epoch == epoch, transcript.isEnabled else { return }
            sharedModels = shared
            sharedModelsVariant = variant

            let micManager = StreamingNemotronMultilingualAsrManager()
            let systemManager = StreamingNemotronMultilingualAsrManager()
            try await micManager.loadFromShared(shared)
            try await systemManager.loadFromShared(shared)
            await micManager.setLanguage(language)
            await systemManager.setLanguage(language)
            await installCallback(on: micManager, source: .mic, epoch: epoch)
            await installCallback(on: systemManager, source: .system, epoch: epoch)
            guard transcript.epoch == epoch, transcript.isEnabled else {
                await micManager.cleanup()
                await systemManager.cleanup()
                return
            }

            managers = [.mic: micManager, .system: systemManager]
            consumerTasks = [
                consume(
                    mic, from: .mic, with: micManager,
                    spoken: decodedSomething[.mic], epoch: epoch),
                consume(
                    system, from: .system, with: systemManager,
                    spoken: decodedSomething[.system], epoch: epoch),
            ]
            status = .live
            publish()
            if let sinks = pendingSinks {
                pendingSinks = nil
                attach?(sinks)
            }
        } catch is CancellationError {
            return
        } catch {
            fail(error.localizedDescription, epoch: epoch)
        }
    }

    private func connectAndConsumeCloud(
        mic: AsyncStream<AudioPacket>,
        system: AsyncStream<AudioPacket>,
        provider: LiveTranscriptionProvider,
        model: String,
        apiKey: String,
        language: String,
        epoch: Int
    ) async {
        var opened: [CloudLiveStream] = []
        do {
            let micStream = try CloudLiveStream(
                provider: provider, model: model, apiKey: apiKey, language: language,
                webSocketFactory: webSocketFactory)
            opened.append(micStream)
            let systemStream = try CloudLiveStream(
                provider: provider, model: model, apiKey: apiKey, language: language,
                webSocketFactory: webSocketFactory)
            opened.append(systemStream)
            connectingCloudStreams.append(contentsOf: opened)

            let micPulse = decodedSomething[.mic]
            let systemPulse = decodedSomething[.system]
            let micEvent: @Sendable (LiveStreamEvent) async -> Void = { [weak self] event in
                micPulse?.withLock { $0 = true }
                await self?.receivedCloud(event, from: .mic, epoch: epoch)
            }
            let micError: @Sendable (Error) async -> Void = { [weak self] error in
                await self?.fail(error.localizedDescription, epoch: epoch)
            }
            let systemEvent: @Sendable (LiveStreamEvent) async -> Void = { [weak self] event in
                systemPulse?.withLock { $0 = true }
                await self?.receivedCloud(event, from: .system, epoch: epoch)
            }
            let systemError: @Sendable (Error) async -> Void = { [weak self] error in
                await self?.fail(error.localizedDescription, epoch: epoch)
            }
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await micStream.start(onEvent: micEvent, onError: micError)
                }
                group.addTask {
                    try await systemStream.start(onEvent: systemEvent, onError: systemError)
                }
                try await group.waitForAll()
            }

            connectingCloudStreams.removeAll { candidate in
                opened.contains { $0 === candidate }
            }
            guard !Task.isCancelled, transcript.epoch == epoch, transcript.isEnabled else {
                for stream in opened { await stream.close() }
                return
            }

            cloudStreams = [.mic: micStream, .system: systemStream]
            consumerTasks = [
                consumeCloud(
                    mic, from: .mic, with: micStream,
                    spoken: micPulse, epoch: epoch),
                consumeCloud(
                    system, from: .system, with: systemStream,
                    spoken: systemPulse, epoch: epoch),
            ]
            status = .live
            publish()
            if let sinks = pendingSinks {
                pendingSinks = nil
                attach?(sinks)
            }
        } catch is CancellationError {
            connectingCloudStreams.removeAll { candidate in
                opened.contains { $0 === candidate }
            }
            for stream in opened { await stream.close() }
            return
        } catch {
            connectingCloudStreams.removeAll { candidate in
                opened.contains { $0 === candidate }
            }
            for stream in opened { await stream.close() }
            fail(error.localizedDescription, epoch: epoch)
        }
    }

    nonisolated private func consumeCloud(
        _ stream: AsyncStream<AudioPacket>,
        from source: Source,
        with cloud: CloudLiveStream,
        spoken pulse: OSAllocatedUnfairLock<Bool>?,
        epoch: Int
    ) -> Task<Void, Never> {
        let tracksPause = cloud.commitsOnPause
        return Task { [weak self] in
            do {
                for await packet in stream {
                    guard !Task.isCancelled else { return }
                    let seconds = Double(packet.buffer.frameLength)
                        / packet.buffer.format.sampleRate
                    try await cloud.send(packet.buffer)
                    guard tracksPause else { continue }
                    let spoken = pulse?.withLock { decoded -> Bool in
                        defer { decoded = false }
                        return decoded
                    } ?? false
                    await self?.decoded(
                        seconds: seconds, spoken: spoken, from: source, epoch: epoch)
                }
            } catch is CancellationError {
                return
            } catch {
                await self?.fail(error.localizedDescription, epoch: epoch)
            }
        }
    }

    private func receivedCloud(_ event: LiveStreamEvent, from source: Source, epoch: Int) {
        guard transcript.epoch == epoch else { return }
        let milliseconds = Int(Date().timeIntervalSince(startedAt) * 1000)
        switch event {
        case .partial(let text):
            pendingCloudCommit.remove(source)
            transcript.applyPartial(
                speaker: source.speaker, text: text, startMilliseconds: milliseconds, epoch: epoch)
        case .final(let text):
            silentSeconds[source] = 0
            pendingCloudCommit.remove(source)
            transcript.applyFinal(
                speaker: source.speaker, text: text, startMilliseconds: milliseconds, epoch: epoch)
        case .segmentEnded:
            silentSeconds[source] = 0
            pendingCloudCommit.remove(source)
            _ = transcript.endSegment(speaker: source.speaker, epoch: epoch)
        case .retractProvisional:
            silentSeconds[source] = 0
            pendingCloudCommit.remove(source)
            _ = transcript.retractProvisional(speaker: source.speaker, epoch: epoch)
        }
        publish()
    }

    private func installCallback(
        on manager: StreamingNemotronMultilingualAsrManager,
        source: Source,
        epoch: Int
    ) async {
        let pulse = decodedSomething[source]
        let generation = commitGeneration[source]
        await manager.setPartialCallback { [weak self] text in
            pulse?.withLock { $0 = true }
            let gen = generation?.withLock { $0 } ?? 0
            Task { await self?.received(text, from: source, epoch: epoch, generation: gen) }
        }
    }

    nonisolated private func consume(
        _ stream: AsyncStream<AudioPacket>,
        from source: Source,
        with manager: StreamingNemotronMultilingualAsrManager,
        spoken pulse: OSAllocatedUnfairLock<Bool>?,
        epoch: Int
    ) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                for await packet in stream {
                    guard !Task.isCancelled else { return }
                    let seconds = Double(packet.buffer.frameLength)
                        / packet.buffer.format.sampleRate
                    _ = try await manager.process(audioBuffer: packet.buffer)
                    let spoken = pulse?.withLock { decoded -> Bool in
                        defer { decoded = false }
                        return decoded
                    } ?? false
                    await self?.decoded(
                        seconds: seconds, spoken: spoken, from: source, epoch: epoch)
                }
            } catch is CancellationError {
                return
            } catch {
                await self?.fail(error.localizedDescription, epoch: epoch)
            }
        }
    }

    private func received(
        _ text: String, from source: Source, epoch: Int, generation: Int
    ) {
        guard transcript.epoch == epoch else { return }
        if generation > (appliedGeneration[source] ?? 0) {
            appliedGeneration[source] = generation
            partials.finishCommit(source.speaker)
        }
        guard let text = partials.text(from: text, for: source.speaker) else { return }
        let milliseconds = Int(Date().timeIntervalSince(startedAt) * 1000)
        transcript.applyPartial(
            speaker: source.speaker,
            text: text,
            startMilliseconds: milliseconds,
            epoch: epoch
        )
        publish()
    }

    /// How much audio a side has to go through without decoding a word before
    /// its block is closed. Tokens only arrive while someone is speaking, so a
    /// gap in them is a pause — the audio needs no second listen to hear it.
    ///
    /// Measured in audio rather than on the clock: the model can fall a couple
    /// of seconds behind while it warms up, and a stopwatch reads that as a
    /// pause and cuts the sentence it is still working through.
    private static let pauseEndingABlock: Double = 2

    private func decoded(
        seconds: Double, spoken: Bool, from source: Source, epoch: Int
    ) async {
        guard transcript.epoch == epoch else { return }
        guard !spoken else {
            silentSeconds[source] = 0
            return
        }
        let silence = (silentSeconds[source] ?? 0) + seconds
        silentSeconds[source] = silence
        guard silence >= Self.pauseEndingABlock else { return }
        await endSegment(on: source, epoch: epoch)
    }

    /// Closes the block and asks the engine to commit, which clears the
    /// accumulation the next block would otherwise be appended to — the whole
    /// meeting decoded again on every chunk, into one paragraph per speaker.
    private static let idleBufferClearInterval: Double = 10

    private func endSegment(on source: Source, epoch: Int) async {
        if let cloud = cloudStreams[source], cloud.commitsOnPause {
            let hasProvisional = transcript.hasProvisional(speaker: source.speaker, epoch: epoch)
            let shouldCommit = hasProvisional ? true : await cloud.hasAudibleAudioToCommit()
            if shouldCommit {
                guard !pendingCloudCommit.contains(source) else { return }
                pendingCloudCommit.insert(source)
                silentSeconds[source] = 0
                do {
                    let committed = try await cloud.commitPause()
                    if !committed { pendingCloudCommit.remove(source) }
                } catch is CancellationError {
                    pendingCloudCommit.remove(source)
                } catch {
                    pendingCloudCommit.remove(source)
                    fail(error.localizedDescription, epoch: epoch)
                }
            } else if (silentSeconds[source] ?? 0) >= Self.idleBufferClearInterval {
                // Keep a quiet track from accumulating minutes of silent PCM
                // inside OpenAI's server-side input buffer.
                silentSeconds[source] = 0
                await cloud.clearIdleBuffer()
            }
            return
        }
        guard transcript.endSegment(speaker: source.speaker, epoch: epoch) else { return }
        partials.close(source.speaker)
        publish()
        if (try? await managers[source]?.finish()) != nil {
            commitGeneration[source]?.withLock { $0 += 1 }
        }
    }

    /// A dropped buffer here and there is what a bounded queue is for. Live
    /// text is a preview, and losing a fifth of a second of it is not worth
    /// tearing the pipeline down — falling steadily behind is.
    private static let dropWindow: TimeInterval = 5
    private static let dropsBeforeGivingUp = 20

    private func pipelineOverloaded(epoch: Int) {
        guard transcript.epoch == epoch else { return }
        let now = Date()
        drops.append(now)
        drops.removeAll { now.timeIntervalSince($0) > Self.dropWindow }
        guard drops.count >= Self.dropsBeforeGivingUp else { return }

        stopPipeline(releaseSharedModels: false)
        transcript.invalidateActiveEpoch()
        status = .overloaded
        publish()
    }

    private func fail(_ message: String, epoch: Int) {
        guard transcript.epoch == epoch else { return }
        stopPipeline(releaseSharedModels: false)
        transcript.invalidateActiveEpoch()
        status = .error(message)
        publish()
    }

    /// Synchronous cancellation keeps toggle/stop deterministic. Manager
    /// cleanup is scheduled separately; shared models are retained across a
    /// temporary disable and released at the end of the recording.
    private func stopPipeline(releaseSharedModels: Bool) {
        pendingSinks = nil
        attach?(nil)
        let detached = detachPipeline()
        let oldConsumers = detached.consumers
        let oldManagers = detached.managers
        let oldCloud = detached.cloudStreams
        if !oldManagers.isEmpty || !oldCloud.isEmpty {
            Task {
                for stream in oldCloud { await stream.close() }
                for task in oldConsumers { await task.value }
                for manager in oldManagers { await manager.cleanup() }
            }
        }
        if releaseSharedModels {
            sharedModels = nil
            sharedModelsVariant = nil
        }
    }

    private func detachPipeline() -> (
        load: Task<Void, Never>?,
        consumers: [Task<Void, Never>],
        managers: [StreamingNemotronMultilingualAsrManager],
        cloudStreams: [CloudLiveStream]
    ) {
        let oldLoad = loadTask
        oldLoad?.cancel()
        loadTask = nil
        continuations.forEach { $0.finish() }
        continuations.removeAll(keepingCapacity: false)
        let oldConsumers = consumerTasks
        consumerTasks.forEach { $0.cancel() }
        consumerTasks.removeAll(keepingCapacity: false)
        let oldManagers = Array(managers.values)
        managers.removeAll(keepingCapacity: false)
        let oldCloud = Array(cloudStreams.values) + connectingCloudStreams
        cloudStreams.removeAll(keepingCapacity: false)
        connectingCloudStreams.removeAll(keepingCapacity: false)
        return (oldLoad, oldConsumers, oldManagers, oldCloud)
    }

    private func publish() {
        update?(snapshot)
    }
}
