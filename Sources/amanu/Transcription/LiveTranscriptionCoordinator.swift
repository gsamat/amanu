@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import os.lock

actor LiveTranscriptionCoordinator {
    private struct AudioPacket: @unchecked Sendable { var buffer: AVAudioPCMBuffer }
    enum Status: Sendable, Equatable { case idle, paused, loading, live, modelMissing, overloaded, error(String) }
    struct Snapshot: Sendable { let isRecording: Bool, isEnabled: Bool, entries: [LiveTranscriptState.Entry], status: Status }
    struct SessionSinks: Sendable { let mic: LiveAudioBufferRelay.Sink, system: LiveAudioBufferRelay.Sink }
    private enum Source: Sendable, Hashable {
        case mic, system
        var speaker: LiveTranscriptState.Speaker { self == .mic ? .you : .them }
    }

    private static let pauseEndingABlock: Double = 2, dropWindow: TimeInterval = 5, dropsBeforeGivingUp = 20
    private let modelStore: LiveTranscriptionModelStore
    private var transcript = LiveTranscriptState(), status: Status = .idle, isRecording = false, startedAt = Date()
    private var update: (@Sendable (Snapshot) -> Void)?, attach: (@Sendable (SessionSinks?) -> Void)?, pendingSinks: SessionSinks?
    private var drops: [Date] = [], partials = CumulativePartials()
    private var silentSeconds: [Source: Double] = [:], appliedGeneration: [Source: Int] = [:]
    private var decodedSomething: [Source: OSAllocatedUnfairLock<Bool>] = [:], commitGeneration: [Source: OSAllocatedUnfairLock<Int>] = [:]
    private var loadTask: Task<Void, Never>?, consumerTasks: [Task<Void, Never>] = [], continuations: [AsyncStream<AudioPacket>.Continuation] = []
    private var managers: [Source: StreamingNemotronMultilingualAsrManager] = [:], sharedModels: SharedNemotronMultilingualModels?, sharedModelsVariant: URL?

    init(modelStore: LiveTranscriptionModelStore = .init()) { self.modelStore = modelStore }
    var snapshot: Snapshot { Snapshot(isRecording: isRecording, isEnabled: transcript.isEnabled, entries: LiveEchoFilter.visibleEntries(transcript.entries), status: status) }
    func beginRecording(enabled: Bool, language: String, update: @escaping @Sendable (Snapshot) -> Void, attach: @escaping @Sendable (SessionSinks?) -> Void) {
        stopPipeline(releaseSharedModels: true)
        self.update = update
        self.attach = attach
        (startedAt, isRecording) = (Date(), true)
        activate(enabled: enabled, language: language, epoch: transcript.beginRecording(enabled: enabled))
    }
    func setEnabled(_ enabled: Bool, language: String) {
        guard isRecording else { return }
        stopPipeline(releaseSharedModels: false)
        activate(enabled: enabled, language: language, epoch: transcript.setEnabled(enabled))
    }
    private func activate(enabled: Bool, language: String, epoch: Int) {
        status = enabled ? .loading : .paused
        publish()
        if enabled { startPipeline(language: language, epoch: epoch) }
    }
    func finishRecording() async {
        transcript.finishRecording()
        (isRecording, status) = (false, .idle)
        publish()
        (update, attach) = (nil, nil)
        let detached = detachPipeline()
        await detached.load?.value
        await Self.cleanup(detached.consumers, detached.managers)
        (sharedModels, sharedModelsVariant) = (nil, nil)
    }
    private func startPipeline(language: String, epoch: Int) {
        guard modelStore.isReady(language: language) else {
            status = .modelMissing
            publish()
            return
        }
        drops.removeAll(keepingCapacity: true)
        partials.reset()
        silentSeconds.removeAll(keepingCapacity: true)
        decodedSomething = [.mic: .init(initialState: false), .system: .init(initialState: false)]
        commitGeneration = [.mic: .init(initialState: 0), .system: .init(initialState: 0)]
        appliedGeneration = [.mic: 0, .system: 0]
        let makeStream = { AsyncStream<AudioPacket>.makeStream(bufferingPolicy: .bufferingOldest(48)) }
        let (micPair, systemPair) = (makeStream(), makeStream())
        continuations = [micPair.continuation, systemPair.continuation]
        pendingSinks = SessionSinks(mic: makeSink(continuation: micPair.continuation, epoch: epoch), system: makeSink(continuation: systemPair.continuation, epoch: epoch))
        loadTask = Task { [weak self] in await self?.loadAndConsume(mic: micPair.stream, system: systemPair.stream, language: language, epoch: epoch) }
    }
    nonisolated private func makeSink(continuation: AsyncStream<AudioPacket>.Continuation, epoch: Int) -> LiveAudioBufferRelay.Sink {
        { [weak self] in if case .dropped = continuation.yield(AudioPacket(buffer: $0)) { Task { await self?.pipelineOverloaded(epoch: epoch) } } }
    }
    private func loadAndConsume(mic: AsyncStream<AudioPacket>, system: AsyncStream<AudioPacket>, language: String, epoch: Int) async {
        do {
            let variant = modelStore.variantDirectory(language: language)
            let shared: SharedNemotronMultilingualModels
            if let sharedModels, sharedModelsVariant == variant { shared = sharedModels }
            else { shared = try await StreamingNemotronMultilingualAsrManager.preloadShared(from: variant) }
            guard transcript.epoch == epoch, transcript.isEnabled else { return }
            sharedModels = shared
            sharedModelsVariant = variant
            let pair: [(Source, StreamingNemotronMultilingualAsrManager)] = [(.mic, .init()), (.system, .init())]
            for (source, manager) in pair {
                try await manager.loadFromShared(shared)
                await manager.setLanguage(language)
                await installCallback(on: manager, source: source, epoch: epoch)
            }
            guard transcript.epoch == epoch, transcript.isEnabled else {
                for (_, manager) in pair { await manager.cleanup() }
                return
            }
            managers = Dictionary(uniqueKeysWithValues: pair)
            let streams: [Source: AsyncStream<AudioPacket>] = [.mic: mic, .system: system]
            consumerTasks = pair.map { consume(streams[$0.0]!, from: $0.0, with: $0.1, spoken: decodedSomething[$0.0], epoch: epoch) }
            status = .live
            publish()
            if let sinks = pendingSinks {
                pendingSinks = nil
                attach?(sinks)
            }
        } catch is CancellationError {}
        catch { fail(error.localizedDescription, epoch: epoch) }
    }
    private func installCallback(on manager: StreamingNemotronMultilingualAsrManager, source: Source, epoch: Int) async {
        let pulse = decodedSomething[source], generation = commitGeneration[source]
        await manager.setPartialCallback { [weak self] text in
            pulse?.withLock { $0 = true }
            let gen = generation?.withLock { $0 } ?? 0
            Task { await self?.received(text, from: source, epoch: epoch, generation: gen) }
        }
    }
    nonisolated private func consume(_ stream: AsyncStream<AudioPacket>, from source: Source, with manager: StreamingNemotronMultilingualAsrManager, spoken pulse: OSAllocatedUnfairLock<Bool>?, epoch: Int) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                for await packet in stream {
                    guard !Task.isCancelled else { return }
                    _ = try await manager.process(audioBuffer: packet.buffer)
                    let spoken = pulse?.withLock { decoded -> Bool in
                        defer { decoded = false }
                        return decoded
                    } ?? false
                    await self?.decoded(seconds: Double(packet.buffer.frameLength) / packet.buffer.format.sampleRate, spoken: spoken, from: source, epoch: epoch)
                }
            } catch is CancellationError {}
            catch { await self?.fail(error.localizedDescription, epoch: epoch) }
        }
    }
    private func received(_ text: String, from source: Source, epoch: Int, generation: Int) {
        guard transcript.epoch == epoch else { return }
        if generation > (appliedGeneration[source] ?? 0) {
            appliedGeneration[source] = generation
            partials.finishCommit(source.speaker)
        }
        guard let text = partials.text(from: text, for: source.speaker) else { return }
        transcript.applyPartial(speaker: source.speaker, text: text, startMilliseconds: Int(Date().timeIntervalSince(startedAt) * 1000), epoch: epoch)
        publish()
    }
    private func decoded(seconds: Double, spoken: Bool, from source: Source, epoch: Int) async {
        guard transcript.epoch == epoch else { return }
        if spoken { silentSeconds[source] = 0 }
        else {
            let silence = (silentSeconds[source] ?? 0) + seconds
            silentSeconds[source] = silence
            if silence >= Self.pauseEndingABlock { await endSegment(on: source, epoch: epoch) }
        }
    }
    private func endSegment(on source: Source, epoch: Int) async {
        guard transcript.endSegment(speaker: source.speaker, epoch: epoch) else { return }
        partials.close(source.speaker)
        publish()
        if (try? await managers[source]?.finish()) != nil { commitGeneration[source]?.withLock { $0 += 1 } }
    }
    private func pipelineOverloaded(epoch: Int) {
        guard transcript.epoch == epoch else { return }
        let now = Date()
        drops.append(now)
        drops.removeAll { now.timeIntervalSince($0) > Self.dropWindow }
        if drops.count >= Self.dropsBeforeGivingUp { terminate(.overloaded) }
    }
    private func fail(_ message: String, epoch: Int) { if transcript.epoch == epoch { terminate(.error(message)) } }
    private func terminate(_ newStatus: Status) {
        stopPipeline(releaseSharedModels: false)
        transcript.invalidateActiveEpoch()
        status = newStatus
        publish()
    }
    private func stopPipeline(releaseSharedModels: Bool) {
        pendingSinks = nil
        attach?(nil)
        let detached = detachPipeline()
        if !detached.managers.isEmpty { Task { await Self.cleanup(detached.consumers, detached.managers) } }
        if releaseSharedModels { (sharedModels, sharedModelsVariant) = (nil, nil) }
    }
    private static func cleanup(_ consumers: [Task<Void, Never>], _ managers: [StreamingNemotronMultilingualAsrManager]) async {
        for task in consumers { await task.value }
        for manager in managers { await manager.cleanup() }
    }
    private func detachPipeline() -> (load: Task<Void, Never>?, consumers: [Task<Void, Never>], managers: [StreamingNemotronMultilingualAsrManager]) {
        defer { (loadTask, continuations, consumerTasks, managers) = (nil, [], [], [:]) }
        loadTask?.cancel()
        continuations.forEach { $0.finish() }
        consumerTasks.forEach { $0.cancel() }
        return (loadTask, consumerTasks, Array(managers.values))
    }
    private func publish() { update?(snapshot) }
}
