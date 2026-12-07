import AVFoundation
import FluidAudio
import Foundation

actor ParakeetEngine: TranscriptionEngine {
    enum EngineError: TranscriptionFailure, CustomStringConvertible {
        case notPrepared, unreadableAudio(URL, Error?)
        var isPermanent: Bool { if case .unreadableAudio = self { true } else { false } }
        var description: String {
            switch self {
            case .notPrepared: "parakeet engine used before prepare()"
            case .unreadableAudio(let url, let e): "unreadable or empty audio \(url.lastPathComponent)" + (e.map { ": \($0)" } ?? "")
            }
        }
    }
    struct OversizedAudio: TranscriptionFailure, CustomStringConvertible {
        let file: URL, frames: AVAudioFramePosition
        var isPermanent: Bool { true }
        var description: String { "\(file.lastPathComponent) has \(frames) frames, beyond Parakeet's \(AVAudioFrameCount.max)-frame limit" }
    }
    private static func warn(_ message: String) { FileHandle.standardError.write(Data("\(message)\n".utf8)) }
    static func configuredVersion() -> AsrModelVersion {
        switch Config.transcriptionModel() {
        case "v3": return .v3
        case "v2": return .v2
        case let other:
            warn("warning: unknown parakeet model \"\(other)\" — using v3")
            return .v3
        }
    }
    nonisolated let name = "parakeet", model: String, input: TranscriptionInput = .perTrack
    private let version: AsrModelVersion, expected: [Language], languagePolicy: TranscriptionLanguagePolicy
    private var manager: AsrManager?
    init(version: AsrModelVersion = ParakeetEngine.configuredVersion()) {
        self.version = version
        let policy = Config.transcriptionLanguagePolicy(for: "parakeet")
        languagePolicy = policy
        let configured = Config.transcriptionLanguageHint(), codes = policy.expectedLanguages
        if let configured, !configured.isEmpty, codes.isEmpty { Self.warn("warning: parakeet doesn't know language \"\(configured)\" — transcribing without a script hint") }
        if version == .v2, let configured, !configured.isEmpty, configured.lowercased() != "en" { Self.warn("warning: parakeet v2 is English-only but language is \"\(configured)\" — it will transcribe phonetic nonsense rather than fail; set transcription.model to \"v3\"") }
        expected = version == .v3 ? codes.compactMap(Language.init(rawValue:)) : []
        let base = version == .v2 ? "parakeet-tdt-0.6b-v2-coreml" : "parakeet-tdt-0.6b-v3-coreml"
        model = expected.isEmpty ? base : "\(base) (\(expected.map(\.rawValue).joined(separator: "+")))"
    }
    func prepare() async throws {
        try languagePolicy.validate(engine: name, model: model)
        guard manager == nil else { return }
        let models = try await AsrModels.downloadAndLoad(version: version), manager = AsrManager()
        try await manager.loadModels(models)
        self.manager = manager
    }
    func transcribe(_ audio: URL) async throws -> [TranscriptSegment] {
        do {
            let frames = try AVAudioFile(forReading: audio).length
            guard frames > 0 else { throw EngineError.unreadableAudio(audio, nil) }
            guard frames <= AVAudioFramePosition(AVAudioFrameCount.max) else { throw OversizedAudio(file: audio, frames: frames) }
        } catch let error as TranscriptionFailure { throw error }
        catch { throw EngineError.unreadableAudio(audio, error) }
        guard manager != nil else { throw EngineError.notPrepared }
        if let settled = Self.sharedScript(of: expected) { return transcript(from: try await run(audio, hint: settled)) }
        let probe = try await run(audio, hint: nil)
        guard let script = Self.dominantScript(of: probe.text), let hint = expected.first(where: { $0.script == script }) else { return transcript(from: probe) }
        return transcript(from: try await run(audio, hint: hint))
    }
    private func run(_ audio: URL, hint: Language?) async throws -> ASRResult {
        guard let manager else { throw EngineError.notPrepared }
        var state = try TdtDecoderState()
        return try await manager.transcribe(audio, decoderState: &state, language: hint)
    }
    private func transcript(from result: ASRResult) -> [TranscriptSegment] {
        let words = buildWordTimings(from: result.tokenTimings ?? [])
        guard !words.isEmpty else {
            let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? [] : [TranscriptSegment(start: 0, end: result.duration, text: text)]
        }
        return Self.segments(from: words)
    }
    static func sharedScript(of expected: [Language]) -> Language? { expected.first.flatMap { first in expected.allSatisfy { $0.script == first.script } ? first : nil } }
    static func dominantScript(of text: String) -> Script? {
        var latin = 0, cyrillic = 0, greek = 0
        for s in text.unicodeScalars {
            switch s.value {
            case 0x41...0x5A, 0x61...0x7A, 0xC0...0xD6, 0xD8...0xF6, 0xF8...0x24F, 0x1E00...0x1EFF: latin += 1
            case 0x400...0x4FF: cyrillic += 1
            case 0x370...0x3FF, 0x1F00...0x1FFF: greek += 1
            default: continue
            }
        }
        return [(Script.latin, latin), (.cyrillic, cyrillic), (.greek, greek)].filter { $0.1 > 0 }.max { $0.1 < $1.1 }?.0
    }
    func release() async {
        await manager?.cleanup()
        manager = nil
    }
    private static func segments(from words: [WordTiming]) -> [TranscriptSegment] {
        var out: [TranscriptSegment] = [], current: [WordTiming] = []
        func flush() {
            guard let first = current.first, let last = current.last else { return }
            out.append(TranscriptSegment(start: first.startTime, end: last.endTime, text: current.map(\.word).joined(separator: " ")))
            current = []
        }
        for word in words {
            if let last = current.last, word.startTime - last.endTime > 1.0 { flush() }
            current.append(word)
            if word.word.hasSuffix(".") || word.word.hasSuffix("?") || word.word.hasSuffix("!") || current.count >= 60 { flush() }
        }
        flush()
        return out
    }
}
