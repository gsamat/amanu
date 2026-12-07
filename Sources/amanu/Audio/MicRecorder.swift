@preconcurrency import AVFoundation
import AmanuObjC
import Foundation
import os.lock

final class MicRecorder: @unchecked Sendable {
    enum RecorderError: Error, CustomStringConvertible {
        case engineStartFailed(Error), fileCreationFailed(Error), formatUnsupported(AVAudioFormat), noUsableInputDevice
        var description: String {
            switch self {
            case .engineStartFailed(let e): "mic engine start failed: \(e)"
            case .fileCreationFailed(let e): "mic file creation failed: \(e)"
            case .formatUnsupported(let f): "can't downmix mic format \(f)"
            case .noUsableInputDevice: "no usable input device is available yet"
            }
        }
    }

    struct Restart {
        let at: Date
        var gapMs: Int?, paddedMs: Int?, voiceProcessing: Bool?
        var inputWas: String?, inputNow: String?, outputWas: String?, outputNow: String?
        func meta(iso: ISO8601DateFormatter) -> [String: Any] {
            MicRecorder.metaDict(["at": iso.string(from: at)],
                ("gap_ms", gapMs.map { $0 as Any }), ("padded_ms", paddedMs.map { $0 as Any }), ("voice_processing", voiceProcessing.map { $0 as Any }),
                ("input_was", inputWas.map { $0 as Any }), ("input_now", inputNow.map { $0 as Any }), ("output_was", outputWas.map { $0 as Any }), ("output_now", outputNow.map { $0 as Any }))
        }
    }

    struct Capture {
        let requestedVoiceProcessing: Bool, initialVoiceProcessing: Bool, finalVoiceProcessing: Bool
        let inputDevice: String?, outputDevice: String?, sampleRate: Double?, channels: Int?, sampleFormat: String?
        var meta: [String: Any] {
            MicRecorder.metaDict([
                "requested_voice_processing": requestedVoiceProcessing, "initial_voice_processing": initialVoiceProcessing,
                "final_voice_processing": finalVoiceProcessing, "fell_back_to_raw": requestedVoiceProcessing && (!initialVoiceProcessing || !finalVoiceProcessing),
            ], ("input_device", inputDevice.map { $0 as Any }), ("output_device", outputDevice.map { $0 as Any }),
               ("sample_rate_hz", sampleRate.map { Int($0.rounded()) as Any }), ("channels", channels.map { $0 as Any }), ("sample_format", sampleFormat.map { $0 as Any }))
        }
    }

    private struct LockedState {
        var file: AVAudioFile?, writer: TrackWriter?, firstBufferAt: Date?, lastBufferAt: Date?, lastSoundAt: Date?
        var levelMeasurable = true, muted = false, meter = AudioMeterPeak(), log = RestartLog()
    }
    private struct BuildSnapshot: @unchecked Sendable {
        let voiceProcessing: Bool, reusingFile: Bool, checkInputUsability: Bool, url: URL?, existingFile: AVAudioFile?
        let followedCallApps: [String], refused: RefusedDevices
    }
    private struct BuiltEngine: @unchecked Sendable {
        let engine: AVAudioEngine, boundDevice: AudioObjectID?, boundChosenDevice: Bool, voiceProcessingEnabled: Bool
        let inputDevice: String?, outputDevice: String?, refused: RefusedDevices
    }
    private final class LivenessState: @unchecked Sendable { var frames = 0, peak: Float = 0, settled = false }

    private let rebuilds = RebuildRunner(), liveAudio = LiveAudioBufferRelay(), state = OSAllocatedUnfairLock(initialState: LockedState())
    private var engine: AVAudioEngine?, url: URL?, configObserver: NSObjectProtocol?, boundDevice: AudioObjectID?, defaultInputListener: AudioObjectPropertyListenerBlock?
    private(set) var isRecording = false
    private var requestedVoiceProcessing = false, initialVoiceProcessing = false, finalVoiceProcessing = false
    private var restartPending = false, voiceProcessingFailed = false, attachedReusingFile = false, boundChosenDevice = false
    private var restartAttempt = 0
    private var initialInputDevice: String?, initialOutputDevice: String?, captureSampleFormat: String?, inputDevice: String?, outputDevice: String?
    private var captureSampleRate: Double?, captureChannels: Int?
    private var attachedAt = Date.distantPast, followedCallApps: [String] = [], refused = RefusedDevices()

    private static let routeSettle: TimeInterval = 1.5, settleWindow: TimeInterval = 1.5, settleDeadline: TimeInterval = 5, aliveWithin: TimeInterval = 1, stormWindow: TimeInterval = 30
    private static let stormLimit = 3
    private static var defaultInputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    var capture: Capture {
        Capture(requestedVoiceProcessing: requestedVoiceProcessing, initialVoiceProcessing: initialVoiceProcessing, finalVoiceProcessing: finalVoiceProcessing,
                inputDevice: initialInputDevice, outputDevice: initialOutputDevice, sampleRate: captureSampleRate, channels: captureChannels, sampleFormat: captureSampleFormat)
    }
    private var file: AVAudioFile? {
        get { state.withLockUnchecked { $0.file } }
        set { state.withLockUnchecked { ($0.file, $0.writer) = (newValue, newValue.map { TrackWriter(file: $0, label: "mic") }) } }
    }
    var firstBufferAt: Date? { state.withLock { $0.firstBufferAt } }
    var lastSoundAt: Date? { state.withLock { $0.lastSoundAt } }
    var levelMeasurable: Bool { state.withLock { $0.levelMeasurable } }
    func takeMeterPeak() -> Float? { state.withLock { $0.meter.take() } }
    var restarts: [Restart] { state.withLock { $0.log.entries } }
    var isMuted: Bool {
        get { state.withLock { $0.muted } }
        set { state.withLock { ($0.muted, $0.meter) = (newValue, newValue ? AudioMeterPeak() : $0.meter) } }
    }

    func start(writingTo url: URL, callApps: [String] = []) throws {
        guard !isRecording else { return }
        (self.url, followedCallApps, requestedVoiceProcessing) = (url, callApps, Config.micVoiceProcessing())
        let token = rebuilds.invalidate()
        let built = try buildWithFallbacks(snapshot: makeSnapshot(voiceProcessing: requestedVoiceProcessing, reusingFile: false)) { [weak self] in self?.rebuilds.isCurrent(token) ?? false }
        commit(built, reusingFile: false)
        isRecording = true
        (inputDevice, outputDevice, initialInputDevice, initialOutputDevice, initialVoiceProcessing) = (built.inputDevice, built.outputDevice, built.inputDevice, built.outputDevice, built.voiceProcessingEnabled)
        if let format = file?.processingFormat {
            (captureSampleRate, captureChannels, captureSampleFormat) = (format.sampleRate, Int(format.channelCount), Self.name(of: format.commonFormat))
        }
        configObserver = Self.observeConfigurationChanges { [weak self] poster in
            guard let self, let engine = self.engine, poster == ObjectIdentifier(engine) else { return }
            self.handleConfigChange()
        }
        listenForDefaultInputChanges()
    }

    func follow(callApps families: [String]) {
        guard families != followedCallApps else { return }
        followedCallApps = families
        checkRoute()
    }

    func checkRoute() {
        guard isRecording, !restartPending, let target = routeTarget(), target != boundDevice else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.routeSettle) { [weak self] in
            guard let self, self.isRecording, !self.restartPending, let now = self.routeTarget(), now == target, now != self.boundDevice else { return }
            Self.log("mic: microphone moved to \(AudioDevices.name(of: now) ?? "?") (was \(AudioDevices.name(of: self.boundDevice) ?? "?")) — following it")
            self.restartPending = true
            self.restartCapture()
        }
    }

    func stop() {
        guard isRecording else { return }
        (isRecording, restartPending, restartAttempt, attachedReusingFile) = (false, false, 0, false)
        rebuilds.invalidate()
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        stopListeningForDefaultInputChanges()
        _ = detachEngine(retire: true, warnOnTimeout: false)
        state.withLockUnchecked { $0.writer }?.drain()
        state.withLock {
            ($0.file, $0.writer, $0.lastBufferAt, $0.meter) = (nil, nil, nil, AudioMeterPeak())
            $0.log.abandon()
        }
        liveAudio.install(nil)
    }

    func installLiveAudioSink(_ sink: LiveAudioBufferRelay.Sink?) { liveAudio.install(sink) }
    func setLiveAudioPaused(_ paused: Bool) { liveAudio.isPaused = paused }
    private static func log(_ message: String) { FileHandle.standardError.write(Data("\(message)\n".utf8)) }
    private static func metaDict(_ base: [String: Any], _ extras: (String, Any?)...) -> [String: Any] {
        extras.reduce(into: base) { if let v = $1.1 { $0[$1.0] = v } }
    }

    private func detachEngine(retire: Bool = false, warnOnTimeout: Bool = true) -> AVAudioEngine? {
        let old = engine
        engine = nil
        if retire, let old { Self.retireEngine(old, warnOnTimeout: warnOnTimeout) }
        return old
    }

    private func commit(_ built: BuiltEngine, reusingFile: Bool) {
        _ = detachEngine(retire: true)
        (engine, boundDevice, boundChosenDevice, refused) = (built.engine, built.boundDevice, built.boundChosenDevice, built.refused)
        (attachedReusingFile, attachedAt, finalVoiceProcessing) = (reusingFile, Date(), built.voiceProcessingEnabled)
    }

    private func makeSnapshot(voiceProcessing: Bool, reusingFile: Bool) -> BuildSnapshot {
        BuildSnapshot(voiceProcessing: voiceProcessing, reusingFile: reusingFile, checkInputUsability: reusingFile, url: url, existingFile: reusingFile ? file : nil, followedCallApps: followedCallApps, refused: refused)
    }

    private static func retireEngine(_ old: AVAudioEngine, warnOnTimeout: Bool = true) {
        old.stop()
        old.inputNode.removeTap(onBus: 0)
        if !Retiring(old).release(), warnOnTimeout { log("warning: the old mic engine is slow to go away — carrying on without waiting") }
    }

    private func buildEngine(snapshot: BuildSnapshot, voiceProcessing: Bool, refused: inout RefusedDevices, boundChosenDevice: inout Bool, isCurrent: () -> Bool) throws -> BuiltEngine {
        boundChosenDevice = false
        let fallback = AudioDevices.defaultInput()
        let wanted = Self.routeTarget(wanted: MicRoute.preferred(callApps: snapshot.followedCallApps)?.id, fallback: fallback, refused: refused, now: Date())
        if snapshot.checkInputUsability, !AudioDevices.isUsableInput(wanted), !AudioDevices.isUsableInput(fallback) { throw RecorderError.noUsableInputDevice }
        let candidate = AVAudioEngine(), input = candidate.inputNode
        var boundDevice = fallback
        if let wanted, wanted != fallback, !snapshot.checkInputUsability || AudioDevices.isUsableInput(wanted) {
            let name = AudioDevices.name(of: wanted) ?? "?"
            do {
                try input.auAudioUnit.setDeviceID(wanted)
                (boundDevice, boundChosenDevice) = (wanted, true)
                Self.log("mic: recording \(name), the microphone the call is on")
            } catch {
                boundDevice = fallback
                refused.refuse(wanted, at: Date())
                Self.log("warning: cannot record \(name) (\(error)) — using the default mic")
            }
        }
        var voice = voiceProcessing
        if voice {
            do {
                try input.setVoiceProcessingEnabled(true)
                input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            } catch {
                Self.log("warning: mic voice processing unavailable (\(error)) — recording raw mic")
                voice = false
            }
        }
        var tapInstalled = false
        do {
            let inputFormat = input.outputFormat(forBus: 0), existing = snapshot.reusingFile ? snapshot.existingFile : nil
            guard let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: existing?.processingFormat.sampleRate ?? inputFormat.sampleRate, channels: 1, interleaved: false) else {
                throw RecorderError.formatUnsupported(inputFormat)
            }
            if voice {
                try Self.guarded { candidate.connect(candidate.mainMixerNode, to: candidate.outputNode, format: monoFormat) }
                try installVoiceTap(on: input, format: monoFormat, reusingFile: existing != nil)
            } else {
                try installRawTap(on: input, inputFormat: inputFormat, monoFormat: monoFormat)
            }
            tapInstalled = true
            if existing == nil {
                guard isCurrent() else { throw CancellationError() }
                do { file = try AVAudioFile(forWriting: snapshot.url!, settings: AudioFormats.pcmSettings(sampleRate: monoFormat.sampleRate, channels: 1), commonFormat: monoFormat.commonFormat, interleaved: monoFormat.isInterleaved) }
                catch { throw RecorderError.fileCreationFailed(error) }
            }
            do {
                var startError: Error?
                try Self.guarded {
                    candidate.prepare()
                    do { try candidate.start() } catch { startError = error }
                }
                if let startError { throw startError }
            } catch {
                input.removeTap(onBus: 0)
                tapInstalled = false
                if existing == nil, isCurrent() { file = nil }
                throw RecorderError.engineStartFailed(error)
            }
            let voiceEnabled = input.isVoiceProcessingEnabled
            Self.log("mic: voiceProcessing=\(voiceEnabled) input=\(input.outputFormat(forBus: 0)) tap=\(monoFormat)")
            return BuiltEngine(engine: candidate, boundDevice: boundDevice, boundChosenDevice: boundChosenDevice, voiceProcessingEnabled: voiceEnabled,
                               inputDevice: AudioDevices.name(of: boundDevice) ?? AudioDevices.defaultInputName(), outputDevice: AudioDevices.defaultOutputName(), refused: refused)
        } catch {
            if tapInstalled { input.removeTap(onBus: 0) }
            if boundChosenDevice, let boundDevice { refused.refuse(boundDevice, at: Date()) }
            throw error
        }
    }

    private static func name(of format: AVAudioCommonFormat) -> String {
        [AVAudioCommonFormat.pcmFormatFloat32: "float32", .pcmFormatFloat64: "float64", .pcmFormatInt16: "int16", .pcmFormatInt32: "int32", .otherFormat: "other"][format] ?? "unknown"
    }

    private func recordBufferArrival() -> TrackWriter? {
        state.withLockUnchecked { s in
            guard let writer = s.writer else { return nil }
            let now = Date()
            if s.firstBufferAt == nil { s.firstBufferAt = now }
            s.lastBufferAt = now
            return writer
        }
    }

    private func installVoiceTap(on input: AVAudioInputNode, format: AVAudioFormat, reusingFile: Bool) throws {
        let checkFrames = Int(format.sampleRate * (reusingFile ? 3 : 1)), liveness = LivenessState()
        try Self.guarded {
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
                guard let self, let writer = self.recordBufferArrival() else { return }
                if !liveness.settled {
                    let frames = Int(buffer.frameLength)
                    if let data = buffer.floatChannelData?[0] { for i in 0..<frames { liveness.peak = max(liveness.peak, abs(data[i])) } }
                    liveness.frames += frames
                    if liveness.frames >= checkFrames {
                        liveness.settled = true
                        if liveness.peak == 0 { return DispatchQueue.main.async { self.fallBackToRaw() } }
                    }
                }
                self.writeTracked(buffer, to: writer)
            }
        }
    }

    private func writeTracked(_ buffer: AVAudioPCMBuffer, to writer: TrackWriter) {
        let silence = pendingGap(before: buffer, rate: writer.file.processingFormat.sampleRate), peak = AudioLevel.peak(of: buffer)
        let muted = state.withLock { s -> Bool in
            if let peak {
                if peak >= AudioLevel.speechThreshold { s.lastSoundAt = Date() }
                if !s.muted { s.meter.add(peak) }
            } else { s.levelMeasurable = false }
            return s.muted
        }
        guard let outgoing = muted ? AudioLevel.silence(like: buffer) : buffer else { return }
        writer.write(outgoing, after: silence)
        liveAudio.forward(outgoing)
    }

    private func installRawTap(on input: AVAudioInputNode, inputFormat: AVAudioFormat, monoFormat: AVAudioFormat) throws {
        guard let converter = Self.downmixConverter(from: inputFormat, to: monoFormat) else { throw RecorderError.formatUnsupported(inputFormat) }
        let sameRate = inputFormat.sampleRate == monoFormat.sampleRate, ratio = monoFormat.sampleRate / inputFormat.sampleRate
        try Self.guarded {
            input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] buffer, _ in
                guard let self, let writer = self.recordBufferArrival(),
                      let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: AVAudioFrameCount(Double(buffer.frameCapacity) * ratio) + 64) else { return }
                do { if sameRate { try converter.convert(to: mono, from: buffer) } else { try Self.convertResampling(buffer, to: mono, using: converter) } }
                catch { return Self.log("mic downmix failed: \(error)") }
                self.writeTracked(mono, to: writer)
            }
        }
    }

    static func downmixConverter(from inputFormat: AVAudioFormat, to monoFormat: AVAudioFormat) -> AVAudioConverter? {
        guard let converter = AVAudioConverter(from: inputFormat, to: monoFormat) else { return nil }
        if monoFormat.channelCount == 1, !converter.channelMap.isEmpty, converter.channelMap.allSatisfy({ $0.intValue < 0 }) { converter.channelMap = [0] }
        return converter
    }
    static func guarded(_ body: () -> Void) throws { try AmanuObjCExceptionCatcher.catching(body) }
    static func silenceFrames(gap: TimeInterval, sampleRate: Double) -> AVAudioFrameCount { gap > 0.05 && sampleRate > 0 ? AVAudioFrameCount(gap * sampleRate) : 0 }

    private static func convertResampling(_ buffer: AVAudioPCMBuffer, to mono: AVAudioPCMBuffer, using converter: AVAudioConverter) throws {
        final class Feed: @unchecked Sendable { var done = false }
        let feed = Feed()
        var convertError: NSError?
        converter.convert(to: mono, error: &convertError) { _, outStatus in
            defer { feed.done = true }
            outStatus.pointee = feed.done ? .noDataNow : .haveData
            return feed.done ? nil : buffer
        }
        if let convertError { throw convertError }
    }

    private func routeTarget() -> AudioObjectID? {
        Self.routeTarget(wanted: MicRoute.preferred(callApps: followedCallApps)?.id, fallback: AudioDevices.defaultInput(), refused: refused, now: Date())
    }
    private var audioIsFlowing: Bool { state.withLock { $0.lastBufferAt }.map { $0 > attachedAt && Date().timeIntervalSince($0) < Self.aliveWithin } ?? false }

    private func buildWithFallbacks(snapshot: BuildSnapshot, isCurrent: () -> Bool) throws -> BuiltEngine {
        var refused = snapshot.refused, lastBoundChosen = false, built: BuiltEngine?
        try Self.attachWithFallbacks(voiceProcessing: snapshot.voiceProcessing, attempt: { voice in
            do { built = try self.buildEngine(snapshot: snapshot, voiceProcessing: voice, refused: &refused, boundChosenDevice: &lastBoundChosen, isCurrent: isCurrent) }
            catch {
                Self.log("mic: capture would not start (voiceProcessing=\(voice)): \(error)")
                throw error
            }
        }, failedOnChosenDevice: { lastBoundChosen })
        guard let built else { throw RecorderError.engineStartFailed(CocoaError(.featureUnsupported)) }
        return built
    }

    private func listenForDefaultInputChanges() {
        var address = Self.defaultInputAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in DispatchQueue.main.async { [weak self] in self?.checkRoute() } }
        let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener)
        if status == noErr { defaultInputListener = listener }
        else { Self.log("warning: cannot watch the default microphone (\(status)) — a mid-meeting change will not be followed") }
    }
    private func stopListeningForDefaultInputChanges() {
        guard let defaultInputListener else { return }
        var address = Self.defaultInputAddress
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, defaultInputListener)
        self.defaultInputListener = nil
    }

    private func handleConfigChange() {
        guard isRecording, !restartPending else { return }
        restartPending = true
        guard Date().timeIntervalSince(attachedAt) <= Self.settleWindow, engine?.isRunning == true else {
            Self.log("mic: input device reconfigured (call app?) — restarting capture")
            return DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.restartCapture() }
        }
        let wait = max(attachedAt.addingTimeInterval(Self.settleDeadline).timeIntervalSinceNow, 0.5)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, self.isRecording else { return }
            if self.audioIsFlowing {
                self.restartPending = false
                return Self.log("mic: configuration change was our own — capture is alive")
            }
            Self.log("mic: no audio after the engine was reconfigured — restarting capture")
            self.restartCapture()
        }
    }

    private func restartCapture() {
        guard isRecording else {
            restartPending = false
            return
        }
        let retiringEngine = detachEngine(), now = Date()
        let (index, recent) = state.withLock { ($0.log.open(at: now, lastBufferAt: $0.lastBufferAt), $0.log.recent(within: Self.stormWindow, of: now)) }
        let storming = recent >= Self.stormLimit
        if storming { Self.log("warning: \(recent) mic restarts in \(Int(Self.stormWindow))s — capturing raw") }
        runRebuild(retiring: retiringEngine, snapshot: makeSnapshot(voiceProcessing: Config.micVoiceProcessing() && !storming && !voiceProcessingFailed, reusingFile: true), restartIndex: index, retryOnFailure: true)
    }

    private func runRebuild(retiring oldEngine: AVAudioEngine?, snapshot: BuildSnapshot, restartIndex: Int?, retryOnFailure: Bool) {
        _ = rebuilds.run(
            build: { [weak self] isCurrent in
                if let oldEngine { Self.retireEngine(oldEngine, warnOnTimeout: false) }
                guard let self, isCurrent() else { throw CancellationError() }
                return try self.buildWithFallbacks(snapshot: snapshot, isCurrent: isCurrent)
            },
            discardStale: { Self.retireEngine($0.engine) },
            complete: { [weak self] result, _ in
                guard let self, self.isRecording else {
                    if case .success(let built) = result { DispatchQueue.global(qos: .utility).async { Self.retireEngine(built.engine) } }
                    self?.restartPending = false
                    return
                }
                switch result {
                case .success(let built):
                    self.commit(built, reusingFile: snapshot.reusingFile)
                    (self.restartPending, self.restartAttempt) = (false, 0)
                    if let restartIndex { self.noteRestart(restartIndex, input: built.inputDevice, output: built.outputDevice, voice: built.voiceProcessingEnabled) }
                case .failure(let error):
                    guard retryOnFailure else {
                        self.restartPending = false
                        self.file = nil
                        return Self.log("mic raw fallback failed: \(error) — session continues without mic track")
                    }
                    self.restartAttempt += 1
                    let delay = Self.retryDelay(forAttempt: self.restartAttempt)
                    self.restartPending = true
                    Self.log("mic: retrying restart in \(Int(delay))s (\(error))")
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        if let self, self.isRecording { self.restartCapture() } else { self?.restartPending = false }
                    }
                }
            })
    }

    private func noteRestart(_ index: Int, input: String?, output: String?, voice: Bool) {
        let (inputWas, outputWas) = (inputDevice, outputDevice)
        state.withLock { $0.log.update(index) { ($0.voiceProcessing, $0.inputWas, $0.inputNow, $0.outputWas, $0.outputNow) = (voice, inputWas, input, outputWas, output) } }
        Self.log("mic: capture restarted — in \(inputDevice ?? "?") → \(input ?? "?"), out \(outputDevice ?? "?") → \(output ?? "?"), voiceProcessing=\(voice)")
        (inputDevice, outputDevice) = (input, output)
    }

    private func pendingGap(before buffer: AVAudioPCMBuffer, rate: Double) -> AVAudioFrameCount {
        let carried = Double(buffer.frameLength) / buffer.format.sampleRate
        return state.withLock { s in
            let index = s.log.openIndex
            guard let gap = s.log.close(now: Date(), carried: carried) else { return 0 }
            let padded = min(gap, Self.longestPad)
            if padded < gap, let index { s.log.notePadded(padded, forEntry: index) }
            return Self.silenceFrames(gap: padded, sampleRate: rate)
        }
    }

    private func fallBackToRaw() {
        guard isRecording, !restartPending else { return }
        (voiceProcessingFailed, restartPending) = (true, true)
        Self.log("warning: voice processing delivered silence — restarting mic raw")
        let retiringEngine = detachEngine(), reusing = attachedReusingFile
        var index: Int?
        if reusing {
            index = state.withLock { $0.log.open(at: Date(), lastBufferAt: $0.lastBufferAt) }
        } else {
            state.withLock { ($0.file, $0.writer, $0.firstBufferAt) = (nil, nil, nil) }
            if let url { try? FileManager.default.removeItem(at: url) }
        }
        runRebuild(retiring: retiringEngine, snapshot: makeSnapshot(voiceProcessing: false, reusingFile: reusing), restartIndex: index, retryOnFailure: reusing)
    }
}
