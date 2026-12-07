import CryptoKit
import Darwin
import Foundation

protocol EchoCancellationBackend: AnyObject {
    var sampleRate: Int { get }
    var hopSize: Int { get }
    func process(microphone: [Float], reference: [Float]) throws -> [Float]
}

enum LocalVQEAssets {
    static let modelName = "localvqe-v1.4-aec-200K-f32.gguf", modelSHA256 = "b6e43138588a83bfe903ab5e143b4020b91c1e1629f5a575ac5855ff0003c731", processorVersion = "localvqe-v1.4-aec-200k-f32-amanu-v4"
    struct URLs { let library: URL, model: URL }
    static var areAvailable: Bool { (try? resolve()) != nil }
    static func resolve() throws -> URLs {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build/localvqe")
        let urls = Runtime.appBundle.map { URLs(library: $0.bundleURL.appendingPathComponent("Contents/Frameworks/liblocalvqe.dylib"), model: $0.bundleURL.appendingPathComponent("Contents/Resources/Models").appendingPathComponent(modelName)) }
            ?? URLs(library: root.appendingPathComponent("lib/liblocalvqe.dylib"), model: root.appendingPathComponent("model").appendingPathComponent(modelName))
        for url in [urls.library, urls.model] where !FileManager.default.isReadableFile(atPath: url.path) { throw EchoCancellationError.missingAsset(url) }
        return urls
    }
}

enum EchoCancellationError: Error, CustomStringConvertible {
    case missingAsset(URL), invalidModel(URL), nativeLibrary(URL, String), missingSymbol(String), modelLoad(String)
    case unsupportedFormat(sampleRate: Int, hopSize: Int), invalidFrame(expected: Int, microphone: Int, reference: Int)
    case processing(code: Int32, message: String), invalidOutput, alreadyFinished
    var description: String {
        switch self {
        case .missingAsset(let url): "LocalVQE asset is missing: \(url.path)"
        case .invalidModel(let url): "LocalVQE model failed its SHA-256 check: \(url.path)"
        case .nativeLibrary(let url, let message): "could not load LocalVQE library at \(url.path): \(message)"
        case .missingSymbol(let name): "LocalVQE library is missing required symbol \(name)"
        case .modelLoad(let message): "could not load the LocalVQE echo model: \(message)"
        case .unsupportedFormat(let sampleRate, let hopSize): "unsupported LocalVQE format: \(sampleRate) Hz, \(hopSize)-sample hops"
        case .invalidFrame(let expected, let microphone, let reference): "LocalVQE needs \(expected) samples per hop; got mic \(microphone), reference \(reference)"
        case .processing(let code, let message): "LocalVQE processing failed (\(code)): \(message)"
        case .invalidOutput: "LocalVQE returned non-finite audio"
        case .alreadyFinished: "LocalVQE stream was already finished"
        }
    }
}

private final class LocalVQEBackend: EchoCancellationBackend {
    private typealias New = @convention(c) (UnsafePointer<CChar>?) -> UInt
    private typealias Free = @convention(c) (UInt) -> Void
    private typealias Process = @convention(c) (UInt, UnsafePointer<Float>?, UnsafePointer<Float>?, Int32, UnsafeMutablePointer<Float>?) -> Int32
    private typealias IntegerProperty = @convention(c) (UInt) -> Int32
    private typealias LastError = @convention(c) (UInt) -> UnsafePointer<CChar>?
    private typealias SetNoiseGate = @convention(c) (UInt, Int32, Float) -> Int32

    let sampleRate: Int, hopSize: Int
    private let library: UnsafeMutableRawPointer, context: UInt, freeContext: Free, processFrame: Process, lastError: LastError

    init(libraryURL: URL, modelURL: URL) throws {
        guard SHA256.hash(data: try Data(contentsOf: modelURL, options: .mappedIfSafe)).map({ String(format: "%02x", $0) }).joined() == LocalVQEAssets.modelSHA256 else { throw EchoCancellationError.invalidModel(modelURL) }
        guard let library = dlopen(libraryURL.path, RTLD_NOW | RTLD_LOCAL) else { throw EchoCancellationError.nativeLibrary(libraryURL, dlerror().map { String(cString: $0) } ?? "unknown loader error") }
        self.library = library
        func symbol<T>(_ name: String) throws -> T {
            guard let value = dlsym(library, name) else { throw EchoCancellationError.missingSymbol(name) }
            return unsafeBitCast(value, to: T.self)
        }
        do {
            let newContext: New = try symbol("localvqe_new")
            freeContext = try symbol("localvqe_free")
            processFrame = try symbol("localvqe_process_frame_f32")
            lastError = try symbol("localvqe_last_error")
            let sampleRateProperty: IntegerProperty = try symbol("localvqe_sample_rate"), hopSizeProperty: IntegerProperty = try symbol("localvqe_hop_length"), setNoiseGate: SetNoiseGate = try symbol("localvqe_set_noise_gate")
            let ctx = modelURL.path.withCString { newContext($0) }
            guard ctx != 0 else { throw EchoCancellationError.modelLoad("native loader returned an empty context") }
            context = ctx
            sampleRate = Int(sampleRateProperty(ctx))
            hopSize = Int(hopSizeProperty(ctx))
            var initialized = false
            defer { if !initialized { freeContext(context) } }
            guard sampleRate == 16_000, hopSize == 256 else { throw EchoCancellationError.unsupportedFormat(sampleRate: sampleRate, hopSize: hopSize) }
            let gateResult = setNoiseGate(ctx, 0, -45)
            guard gateResult == 0 else { throw EchoCancellationError.processing(code: gateResult, message: "could not disable the residual noise gate") }
            initialized = true
        } catch {
            dlclose(library)
            throw error
        }
    }
    deinit {
        freeContext(context)
        dlclose(library)
    }
    func process(microphone: [Float], reference: [Float]) throws -> [Float] {
        guard microphone.count == hopSize, reference.count == hopSize else { throw EchoCancellationError.invalidFrame(expected: hopSize, microphone: microphone.count, reference: reference.count) }
        var output = [Float](repeating: 0, count: hopSize)
        let result = microphone.withUnsafeBufferPointer { mic in reference.withUnsafeBufferPointer { far in output.withUnsafeMutableBufferPointer { processFrame(context, mic.baseAddress, far.baseAddress, Int32(hopSize), $0.baseAddress) } } }
        guard result == 0 else { throw EchoCancellationError.processing(code: result, message: lastError(context).map(String.init(cString:)) ?? "unknown error") }
        guard output.allSatisfy(\.isFinite) else { throw EchoCancellationError.invalidOutput }
        return output
    }
}

final class EchoCanceller {
    static let sampleRate = 16_000, frameSize = 256, referenceHangoverSamples = sampleRate
    static let referenceNoiseFloor: Float = 0.001
    static func gatedReference(_ reference: [Float]) -> [Float] { reference.contains(where: { abs($0) >= referenceNoiseFloor }) ? reference : [Float](repeating: 0, count: reference.count) }

    private enum Preservation { case none, all, mixed([Bool]) }
    private typealias Pending = (microphone: [Float], preservation: Preservation)
    private let backend: EchoCancellationBackend
    private var pending: Pending?, hasSeenActiveReference = false, silentReferenceSamples = 0, finished = false

    convenience init() throws {
        let assets = try LocalVQEAssets.resolve()
        try self.init(backend: LocalVQEBackend(libraryURL: assets.library, modelURL: assets.model))
    }
    init(backend: EchoCancellationBackend) throws {
        guard backend.sampleRate == Self.sampleRate, backend.hopSize == Self.frameSize else { throw EchoCancellationError.unsupportedFormat(sampleRate: backend.sampleRate, hopSize: backend.hopSize) }
        self.backend = backend
    }
    func process(microphone: [Float], reference: [Float], preserveOriginal: Bool = false) throws -> [Float]? {
        guard !finished else { throw EchoCancellationError.alreadyFinished }
        guard microphone.count == Self.frameSize, reference.count == Self.frameSize else { throw EchoCancellationError.invalidFrame(expected: Self.frameSize, microphone: microphone.count, reference: reference.count) }
        let effectiveReference = Self.gatedReference(reference), candidate = try backend.process(microphone: microphone, reference: effectiveReference), previous = pending
        pending = (microphone, preservation(for: effectiveReference, forceOriginal: preserveOriginal))
        return previous.map { select(candidate: candidate, pending: $0) }
    }
    func finish() throws -> [Float]? {
        guard !finished else { return nil }
        finished = true
        guard let pending else { return nil }
        self.pending = nil
        let zeros = [Float](repeating: 0, count: Self.frameSize)
        return select(candidate: try backend.process(microphone: zeros, reference: zeros), pending: pending)
    }
    private func preservation(for reference: [Float], forceOriginal: Bool) -> Preservation {
        var first: Bool?, mixed: [Bool]?
        for index in reference.indices {
            let preserve: Bool
            if reference[index] != 0 { (hasSeenActiveReference, silentReferenceSamples, preserve) = (true, 0, forceOriginal) }
            else if !hasSeenActiveReference { preserve = true }
            else {
                silentReferenceSamples = min(silentReferenceSamples + 1, Self.referenceHangoverSamples + 1)
                preserve = forceOriginal || silentReferenceSamples > Self.referenceHangoverSamples
            }
            if let first, preserve != first, mixed == nil { mixed = [Bool](repeating: first, count: Self.frameSize) }
            else if first == nil { first = preserve }
            mixed?[index] = preserve
        }
        return mixed.map(Preservation.mixed) ?? (first == true ? .all : .none)
    }
    private func select(candidate: [Float], pending: Pending) -> [Float] {
        switch pending.preservation {
        case .none: candidate
        case .all: pending.microphone
        case .mixed(let preserve): candidate.indices.map { preserve[$0] ? pending.microphone[$0] : candidate[$0] }
        }
    }
}
