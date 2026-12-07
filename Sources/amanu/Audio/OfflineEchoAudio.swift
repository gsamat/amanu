import AVFoundation
import CryptoKit
import Foundation

enum OfflineEchoAudio {
    struct Source: Sendable {
        let url: URL
        var channel: Int? = 0, offsetMs: Int = 0
    }
    struct Result: Sendable {
        let directory: URL, frames: Int64
        var microphone: URL { directory.appendingPathComponent("mic.caf") }
        var system: URL { directory.appendingPathComponent("system.caf") }
        func removeAudio() { for name in ["mic.caf", "system.caf", "multichannel.m4a", "multichannel.tmp.m4a", "mixed.m4a"] { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) } }
    }
    enum ProcessingError: Error { case invalidSource, conversion, truncated }

    static func prepare(microphone: Source, system: Source, in directory: URL, cancellerFactory: () throws -> EchoCanceller = { try EchoCanceller() }) throws -> Result {
        let mic = try Reader(microphone), far = try Reader(system), hasReferenceActivity = try containsReferenceActivity(system)
        let sources = try [microphone, system].map { source -> String in
            let attrs = try FileManager.default.attributesOfItem(atPath: source.url.path)
            return "\(source.url.path)|\(attrs[.size] ?? 0)|\((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\(source.channel.map(String.init) ?? "mix")|\(source.offsetMs)"
        }.joined(separator: "\n")
        let digest = SHA256.hash(data: Data("\(LocalVQEAssets.processorVersion)\n\(LocalVQEAssets.modelSHA256)\n\(sources)".utf8)).map { String(format: "%02x", $0) }.joined()
        let work = directory.appendingPathComponent(".transcription-aec-v3-\(digest.prefix(20))", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let result = Result(directory: work, frames: max(mic.totalFrames, far.totalFrames))
        result.removeAudio()
        var completed = false
        defer { if !completed { result.removeAudio() } }
        try write(microphone: mic, reference: far, hasReferenceActivity: hasReferenceActivity, result: result, cancellerFactory: cancellerFactory)
        for url in [result.microphone, result.system] { guard try AVAudioFile(forReading: url).length == result.frames else { throw ProcessingError.truncated } }
        completed = true
        return result
    }
    private static func write(microphone: Reader, reference: Reader, hasReferenceActivity: Bool, result: Result, cancellerFactory: () throws -> EchoCanceller) throws {
        let hop = EchoCanceller.frameSize, format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!, settings = AudioFormats.pcmSettings(sampleRate: 16_000, channels: 1)
        let micFile = try AVAudioFile(forWriting: result.microphone, settings: settings), farFile = try AVAudioFile(forWriting: result.system, settings: settings)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(hop))!, canceller = try hasReferenceActivity ? cancellerFactory() : nil
        var pendingFrames: Int?
        func write(_ samples: [Float], count: Int, to file: AVAudioFile) throws {
            buffer.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: count) }
            try file.write(from: buffer)
        }
        func flush(_ samples: [Float]) throws {
            guard let frames = pendingFrames else { throw ProcessingError.truncated }
            try write(samples, count: frames, to: micFile)
        }
        let window = (15 * 16_000 / hop) * hop
        for position in stride(from: Int64(0), to: result.frames, by: window) {
            try Task.checkCancellation()
            let count = Int(min(Int64(window), result.frames - position))
            var mic: [Float] = [], far: [Float] = []
            mic.reserveCapacity(count)
            far.reserveCapacity(count)
            for offset in stride(from: 0, to: count, by: hop) {
                let frames = min(hop, count - offset)
                mic += try microphone.read(at: position + Int64(offset), count: frames)
                far += try reference.read(at: position + Int64(offset), count: frames)
            }
            for offset in stride(from: 0, to: count, by: hop) {
                try Task.checkCancellation()
                let frames = min(hop, count - offset), pad = [Float](repeating: 0, count: hop - frames)
                let local = Array(mic[offset..<(offset + frames)]) + pad, remote = Array(far[offset..<(offset + frames)]) + pad
                try write(remote, count: frames, to: farFile)
                if let canceller {
                    if let cleaned = try canceller.process(microphone: local, reference: remote) { try flush(cleaned) }
                    pendingFrames = frames
                } else { try write(local, count: frames, to: micFile) }
            }
        }
        if let canceller, let final = try canceller.finish() { try flush(final) }
    }
    private static func containsReferenceActivity(_ source: Source) throws -> Bool {
        let reader = try Reader(source), window = 15 * 16_000
        for position in stride(from: Int64(0), to: reader.totalFrames, by: window) {
            try Task.checkCancellation()
            let count = Int(min(Int64(window), reader.totalFrames - position))
            for offset in stride(from: 0, to: count, by: EchoCanceller.frameSize) {
                if try reader.read(at: position + Int64(offset), count: min(EchoCanceller.frameSize, count - offset)).contains(where: { abs($0) >= EchoCanceller.referenceNoiseFloor }) { return true }
            }
        }
        return false
    }

    private final class Reader: @unchecked Sendable {
        let totalFrames: Int64
        private let start: Int64, file: AVAudioFile, converter: AVAudioConverter, staging: AVAudioPCMBuffer, converted: AVAudioPCMBuffer
        private var readError: Error?
        init(_ source: Source) throws {
            file = try AVAudioFile(forReading: source.url)
            let channels = Int(file.processingFormat.channelCount)
            if let channel = source.channel, !(0..<channels).contains(channel) { throw ProcessingError.invalidSource }
            guard file.length > 0, source.offsetMs >= 0, let mono = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
                  let converter = AVAudioConverter(from: file.processingFormat, to: mono), let staging = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096),
                  let converted = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(EchoCanceller.frameSize)) else { throw ProcessingError.invalidSource }
            self.converter = converter
            self.staging = staging
            self.converted = converted
            if let channel = source.channel { converter.channelMap = [NSNumber(value: channel)] } else if channels > 1 { converter.downmix = true }
            start = Int64(source.offsetMs) * 16
            totalFrames = Int64((Double(file.length) * 16_000 / file.processingFormat.sampleRate).rounded()) + start
        }
        func read(at position: Int64, count: Int) throws -> [Float] {
            var samples = [Float](repeating: 0, count: count)
            let lead = Int(max(0, start - position))
            guard lead < count, position < totalFrames else { return samples }
            let wanted = Int(min(Int64(count - lead), totalFrames - max(position, start)))
            converted.frameLength = 0
            let output = wanted == EchoCanceller.frameSize ? converted : AVAudioPCMBuffer(pcmFormat: converted.format, frameCapacity: AVAudioFrameCount(wanted))!
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { [self] _, status in
                status.pointee = .endOfStream
                guard file.framePosition < file.length else { return nil }
                do {
                    try file.read(into: staging)
                    guard staging.frameLength > 0 else { throw ProcessingError.truncated }
                    status.pointee = .haveData
                    return staging
                } catch {
                    readError = error
                    return nil
                }
            }
            if let err = readError ?? (error as Error?) { throw err }
            guard status != .error, Int(output.frameLength) == wanted else { throw ProcessingError.truncated }
            for i in 0..<wanted { samples[lead + i] = output.floatChannelData![0][i] }
            return samples
        }
    }
}
