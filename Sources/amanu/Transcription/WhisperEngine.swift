import AVFoundation
import Foundation
import whisper

struct WhisperRuntimeSegment: Equatable, Sendable { let start: TimeInterval, end: TimeInterval, text: String }

protocol WhisperRuntime: Sendable {
    func prepare(model: URL, vadModel: URL?) async throws
    func transcribe(samples: [Float], language: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> [WhisperRuntimeSegment]
    func release() async
}

actor WhisperEngine: TranscriptionEngine {
    enum Progress: Equatable, Sendable { case downloading(WhisperModelStore.Progress), transcribing(Double) }
    enum EngineError: Swift.Error, TranscriptionFailure, CustomStringConvertible {
        case unreadableAudio(URL, Swift.Error?), invalidChunkDuration
        var isPermanent: Bool { if case .unreadableAudio = self { true } else { false } }
        var description: String {
            switch self {
            case .unreadableAudio(let url, let error): "unreadable or empty audio \(url.lastPathComponent)" + (error.map { ": \($0)" } ?? "")
            case .invalidChunkDuration: "whisper chunk duration must be greater than zero"
            }
        }
    }
    nonisolated let name = "whisper", model: String, input: TranscriptionInput = .perTrack, usesVAD: Bool, language: String?
    private let modelStore: WhisperModelStore, vadModelStore: WhisperModelStore, runtime: any WhisperRuntime
    private let languagePolicy: TranscriptionLanguagePolicy, maximumSamples: Int, progress: @Sendable (Progress) -> Void
    init(modelStore: WhisperModelStore = .init(), runtime: any WhisperRuntime = WhisperCPPRuntime(), vadModelStore: WhisperModelStore = .init(manifest: WhisperModelStore.vadManifest), usesVAD: Bool = Config.whisperVAD(), languagePolicy: TranscriptionLanguagePolicy = Config.transcriptionLanguagePolicy(for: "whisper"), expectedLanguages: [String]? = nil, chunkDuration: TimeInterval = 10 * 60, progress: @escaping @Sendable (Progress) -> Void = { _ in }) {
        self.modelStore = modelStore
        self.vadModelStore = vadModelStore
        self.usesVAD = usesVAD
        self.runtime = runtime
        self.languagePolicy = languagePolicy
        language = MeetingLanguages.pin(for: expectedLanguages ?? languagePolicy.expectedLanguages)
        maximumSamples = Int((chunkDuration * 16_000).rounded())
        self.progress = progress
        model = modelStore.manifest.id
    }
    func prepare() async throws {
        try languagePolicy.validate(engine: name, model: model)
        try await runtime.prepare(
            model: try await modelStore.download { [progress] in progress(.downloading($0)) },
            vadModel: try await usesVAD ? vadModelStore.download { [progress] in progress(.downloading($0)) } : nil)
    }
    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        guard maximumSamples > 0 else { throw EngineError.invalidChunkDuration }
        let reader: WhisperPCMReader
        do { reader = try WhisperPCMReader(audio: audio, maximumSamples: maximumSamples) } catch { throw EngineError.unreadableAudio(audio, error) }
        var out: [TranscriptSegment] = [], processedSamples = 0
        while true {
            let samples: [Float]
            do {
                guard let next = try reader.nextChunk() else { break }
                samples = next
            } catch let error where error is CancellationError || error is EngineError { throw error }
            catch { throw EngineError.unreadableAudio(audio, error) }
            try Task.checkCancellation()
            let base = processedSamples, count = samples.count, chunkStart = Double(base) / 16_000, total = max(reader.estimatedSampleCount, base + count)
            let segments = try await runtime.transcribe(samples: samples, language: language) { [progress] in progress(.transcribing(min(1, (Double(base) + Double(count) * $0) / Double(total)))) }
            out += segments.compactMap {
                let text = $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return text.isEmpty ? nil : TranscriptSegment(start: chunkStart + $0.start, end: chunkStart + $0.end, text: text)
            }
            processedSamples += count
        }
        progress(.transcribing(1))
        return out
    }
    func release() async { await runtime.release() }
}

final class WhisperPCMReader {
    static let sampleRate: Double = 16_000
    let estimatedSampleCount: Int
    private let file: AVAudioFile, converter: AVAudioConverter, inputBuffer: AVAudioPCMBuffer, outputFormat: AVAudioFormat, maximumSamples: Int
    private var reachedEnd = false
    init(audio: URL, maximumSamples: Int) throws {
        guard maximumSamples > 0 else { throw WhisperEngine.EngineError.invalidChunkDuration }
        file = try AVAudioFile(forReading: audio)
        guard file.length > 0, file.processingFormat.sampleRate > 0,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: format),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(32_768)) else { throw WhisperEngine.EngineError.unreadableAudio(audio, nil) }
        if file.processingFormat.channelCount > 1 { converter.downmix = true }
        outputFormat = format
        self.converter = converter
        inputBuffer = buffer
        self.maximumSamples = maximumSamples
        estimatedSampleCount = Int((Double(file.length) * Self.sampleRate / file.processingFormat.sampleRate).rounded())
    }
    func nextChunk() throws -> [Float]? {
        guard !reachedEnd, let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(maximumSamples)) else { return nil }
        var conversionError: NSError?, readError: Swift.Error?
        let status = converter.convert(to: output, error: &conversionError) { [self] requested, state in
            if file.framePosition >= file.length {
                state.pointee = .endOfStream
                return nil
            }
            do {
                try file.read(into: inputBuffer, frameCount: min(requested, inputBuffer.frameCapacity))
                guard inputBuffer.frameLength > 0 else { throw CocoaError(.fileReadCorruptFile) }
                state.pointee = .haveData
                return inputBuffer
            } catch {
                readError = error
                state.pointee = .endOfStream
                return nil
            }
        }
        if let error = readError ?? conversionError { throw error }
        if status == .endOfStream { reachedEnd = true }
        guard output.frameLength > 0, let channel = output.floatChannelData?[0] else {
            reachedEnd = true
            return nil
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}

private final class WhisperCPPRuntime: WhisperRuntime, @unchecked Sendable {
    enum RuntimeError: Swift.Error, CustomStringConvertible {
        case modelLoadFailed(URL), notPrepared, inferenceFailed(Int32)
        var description: String {
            switch self {
            case .modelLoadFailed(let url): "whisper.cpp could not load \(url.lastPathComponent)"
            case .notPrepared: "whisper.cpp used before prepare()"
            case .inferenceFailed(let code): "whisper.cpp inference failed (\(code))"
            }
        }
    }
    private let contextLock = NSLock()
    private var context: OpaquePointer?, vadModel: URL?
    func prepare(model: URL, vadModel: URL?) async throws {
        try await DedicatedThread.run("whisper load") { [self] in
            try contextLock.withLock {
                self.vadModel = vadModel
                if context != nil { return }
                var params = whisper_context_default_params()
                params.use_gpu = true
                context = model.path.withCString { whisper_init_from_file_with_params($0, params) }
                guard context != nil else { throw RuntimeError.modelLoadFailed(model) }
            }
        }
    }
    func transcribe(samples: [Float], language: String?, progress: @escaping @Sendable (Double) -> Void) async throws -> [WhisperRuntimeSegment] {
        let run = WhisperRunState(progress: progress)
        return try await withTaskCancellationHandler { try await DedicatedThread.run("whisper") { [self] in try decode(samples, language, run) } } onCancel: { run.cancel() }
    }
    private func decode(_ samples: [Float], _ language: String?, _ run: WhisperRunState) throws -> [WhisperRuntimeSegment] {
        try contextLock.withLock {
            guard let context else { throw RuntimeError.notPrepared }
            var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
            params.n_threads = Int32(max(1, min(8, ProcessInfo.processInfo.activeProcessorCount)))
            (params.translate, params.no_context, params.no_timestamps, params.single_segment) = (false, true, false, false)
            (params.print_special, params.print_progress, params.print_realtime, params.print_timestamps, params.token_timestamps) = (false, false, false, false, false)
            let opaque = Unmanaged.passUnretained(run).toOpaque()
            params.progress_callback = { _, _, pct, ptr in if let ptr { Unmanaged<WhisperRunState>.fromOpaque(ptr).takeUnretainedValue().report(Double(pct) / 100) } }
            params.progress_callback_user_data = opaque
            params.abort_callback = { $0.map { Unmanaged<WhisperRunState>.fromOpaque($0).takeUnretainedValue().isCancelled } ?? false }
            params.abort_callback_user_data = opaque
            let code: Int32 = samples.withUnsafeBufferPointer { pcm in
                (language ?? "auto").withCString { value in
                    params.language = value
                    func runFull(_ path: UnsafePointer<CChar>?) -> Int32 {
                        WhisperVADParameters.apply(to: &params, modelPath: path)
                        return whisper_full(context, params, pcm.baseAddress, Int32(pcm.count))
                    }
                    return vadModel.map { $0.path.withCString { runFull($0) } } ?? runFull(nil)
                }
            }
            if run.isCancelled { throw CancellationError() }
            guard code == 0 else { throw RuntimeError.inferenceFailed(code) }
            return (0..<Int(whisper_full_n_segments(context))).compactMap { index in
                guard let bytes = whisper_full_get_segment_text(context, Int32(index)) else { return nil }
                return WhisperRuntimeSegment(start: Double(whisper_full_get_segment_t0(context, Int32(index))) / 100, end: Double(whisper_full_get_segment_t1(context, Int32(index))) / 100, text: String(cString: bytes))
            }
        }
    }
    func release() async {
        contextLock.withLock {
            if let context { whisper_free(context) }
            (context, vadModel) = (nil, nil)
        }
    }
    deinit { contextLock.withLock { if let context { whisper_free(context) } } }
}

private final class WhisperRunState: @unchecked Sendable {
    private let lock = NSLock(), progress: @Sendable (Double) -> Void
    private var cancelled = false
    init(progress: @escaping @Sendable (Double) -> Void) { self.progress = progress }
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
    func report(_ value: Double) { progress(min(1, max(0, value))) }
}
