import CTranscribe
import Foundation

protocol GigaAMRuntime: Sendable {
    func prepare(model: URL) async throws
    func transcribe(samples: [Float]) async throws -> String
    func release() async
}

actor GigaAMEngine: TranscriptionEngine {
    enum Progress: Equatable, Sendable { case downloading(GigaAMModelStore.Progress), transcribing(Double) }
    enum EngineError: Swift.Error, TranscriptionFailure, CustomStringConvertible {
        case unreadableAudio(URL, Swift.Error?), invalidChunkDuration
        var isPermanent: Bool { if case .unreadableAudio = self { true } else { false } }
        var description: String {
            switch self {
            case .unreadableAudio(let url, let error): "unreadable or empty audio \(url.lastPathComponent)" + (error.map { ": \($0)" } ?? "")
            case .invalidChunkDuration: "GigaAM chunk duration must be greater than zero"
            }
        }
    }
    nonisolated let name = "gigaam", model: String, input: TranscriptionInput = .perTrack
    private let modelStore: GigaAMModelStore, runtime: any GigaAMRuntime, languagePolicy: TranscriptionLanguagePolicy, maximumSamples: Int, progress: @Sendable (Progress) -> Void
    init(modelStore: GigaAMModelStore = .init(), runtime: any GigaAMRuntime = GigaAMCPPRuntime(), chunkDuration: TimeInterval = 20, progress: @escaping @Sendable (Progress) -> Void = { _ in }) {
        self.modelStore = modelStore
        self.runtime = runtime
        languagePolicy = Config.transcriptionLanguagePolicy(for: "gigaam")
        maximumSamples = Int((chunkDuration * 16_000).rounded())
        self.progress = progress
        model = modelStore.manifest.id
    }
    func prepare() async throws {
        try languagePolicy.validate(engine: name, model: model)
        try await runtime.prepare(model: try await modelStore.download { [progress] in progress(.downloading($0)) })
    }
    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        guard maximumSamples > 0 else { throw EngineError.invalidChunkDuration }
        let reader: WhisperPCMReader
        do { reader = try WhisperPCMReader(audio: audio, maximumSamples: maximumSamples) }
        catch { throw EngineError.unreadableAudio(audio, error) }
        var result: [TranscriptSegment] = [], processed = 0
        while true {
            let samples: [Float]
            do {
                guard let next = try reader.nextChunk() else { break }
                samples = next
            } catch is CancellationError { throw CancellationError() }
            catch { throw EngineError.unreadableAudio(audio, error) }
            try Task.checkCancellation()
            let start = Double(processed) / 16_000
            let text = try await runtime.transcribe(samples: samples).trimmingCharacters(in: .whitespacesAndNewlines)
            processed += samples.count
            if !text.isEmpty { result.append(.init(start: start, end: Double(processed) / 16_000, text: text)) }
            progress(.transcribing(min(1, Double(processed) / Double(max(reader.estimatedSampleCount, processed)))))
        }
        progress(.transcribing(1))
        return result
    }
    func release() async { await runtime.release() }
}

private final class GigaAMCPPRuntime: GigaAMRuntime, @unchecked Sendable {
    enum RuntimeError: Swift.Error, CustomStringConvertible {
        case openFailed(String), notPrepared, runFailed(String)
        var description: String {
            switch self {
            case .openFailed(let message): "transcribe.cpp could not load GigaAM: \(message)"
            case .notPrepared: "GigaAM used before prepare()"
            case .runFailed(let message): "GigaAM transcription failed: \(message)"
            }
        }
    }
    private let lock = NSLock()
    private var session: OpaquePointer?
    func prepare(model: URL) async throws {
        try await DedicatedThread.run("gigaam load") { [self] in
            try lock.withLock {
                guard session == nil else { return }
                var opened: OpaquePointer?
                let status = model.path.withCString { transcribe_open($0, nil, nil, &opened) }
                guard status == TRANSCRIBE_OK, let opened else { throw RuntimeError.openFailed(Self.message(status)) }
                session = opened
            }
        }
    }
    func transcribe(samples: [Float]) async throws -> String {
        let state = GigaAMRunState()
        return try await withTaskCancellationHandler {
            try await DedicatedThread.run("gigaam") { [self] () throws -> String in
                try lock.withLock {
                    guard let session else { throw RuntimeError.notPrepared }
                    transcribe_set_abort_callback(session, { opaque in
                        opaque.map { Unmanaged<GigaAMRunState>.fromOpaque($0).takeUnretainedValue().cancelled } ?? false
                    }, Unmanaged.passUnretained(state).toOpaque())
                    defer { transcribe_set_abort_callback(session, nil, nil) }
                    var params = transcribe_run_params()
                    transcribe_run_params_init(&params)
                    params.language = nil
                    let status = samples.withUnsafeBufferPointer { transcribe_run(session, $0.baseAddress, Int32($0.count), &params) }
                    if status == TRANSCRIBE_ERR_ABORTED { throw CancellationError() }
                    guard status == TRANSCRIBE_OK else { throw RuntimeError.runFailed(Self.message(status)) }
                    return transcribe_full_text(session).map { String(cString: $0) } ?? ""
                }
            }
        } onCancel: { state.cancel() }
    }
    func release() async {
        lock.withLock {
            transcribe_session_free(session)
            session = nil
        }
    }
    deinit { lock.withLock { if let session { transcribe_session_free(session) } } }
    private static func message(_ status: transcribe_status) -> String { String(cString: transcribe_status_string(Int32(status.rawValue))) }
}

private final class GigaAMRunState: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var cancelled: Bool { lock.withLock { value } }
    func cancel() { lock.withLock { value = true } }
}
