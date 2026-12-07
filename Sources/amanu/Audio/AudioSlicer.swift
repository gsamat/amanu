import AVFoundation
import Foundation

enum AudioSlicer {
    struct Slice: Sendable { let url: URL, offset: TimeInterval }
    enum SliceError: Error, CustomStringConvertible {
        case unreadable(URL, Error?), unwritable(URL, Error)
        var description: String {
            switch self {
            case .unreadable(let url, let error): "can't read \(url.lastPathComponent)\(error.map { ": \($0)" } ?? "")"
            case .unwritable(let url, let error): "can't write \(url.lastPathComponent): \(error)"
            }
        }
    }
    static let encodedBitRate = 64_000
    static func slice(_ source: URL, every seconds: TimeInterval, into directory: URL, window: TimeInterval = 30) async throws -> [Slice] {
        try await Task.detached(priority: .utility) { try sliceNow(source, every: seconds, into: directory, window: window) }.value
    }
    static func bitRate(sampleRate: Double, channels: UInt32) -> Int { (sampleRate < 32_000 ? 32_000 : 64_000) * Int(max(1, channels)) }
    static func sliceLength(bytes: Int64, duration: TimeInterval, limit: Int64, maxDuration: TimeInterval = .infinity, margin: Double = 0.85, minimumBytesPerSecond: Double = 0) -> TimeInterval? {
        guard bytes > limit || duration > maxDuration, duration > 0, bytes > 0 else { return nil }
        let bytesPerSecond = max(Double(bytes) / duration, minimumBytesPerSecond > 0 ? minimumBytesPerSecond : Double(encodedBitRate) / 8)
        return max(60, min(maxDuration, Double(limit) * margin / bytesPerSecond))
    }
    static func cuts(levels: [Float], bucket: TimeInterval, every seconds: TimeInterval, window: TimeInterval) -> [TimeInterval] {
        guard !levels.isEmpty, bucket > 0, seconds > bucket else { return [] }
        let duration = Double(levels.count) * bucket, half = Int((0.25 / bucket).rounded()), minimumTail = min(5.0, seconds * 0.25)
        var cuts: [TimeInterval] = [], start: TimeInterval = 0
        while duration - start > seconds {
            let startBucket = Int((start / bucket).rounded(.down)), last = min(levels.count - 1, Int(((start + seconds) / bucket).rounded(.down)))
            let maxAllowed = min(last, Int(((duration - minimumTail) / bucket).rounded(.down))), effectiveLast = maxAllowed > startBucket ? maxAllowed : last
            guard effectiveLast > startBucket else { break }
            let clampedFirst = min(max(Int(((start + seconds - max(0, window)) / bucket).rounded(.up)), startBucket + 1), effectiveLast)
            var best = effectiveLast, quietest = Float.greatestFiniteMagnitude
            for index in stride(from: effectiveLast, through: clampedFirst, by: -1) {
                let lo = max(0, index - half), hi = min(levels.count, index + half + 1)
                guard hi > lo else { continue }
                let level = levels[lo..<hi].reduce(0, +) / Float(hi - lo)
                if level < quietest { (quietest, best) = (level, index) }
            }
            let nextStart = Double(best) * bucket
            guard nextStart > start else { break }
            start = nextStart
            cuts.append(start)
        }
        return cuts
    }
    private static func openInput(_ source: URL) throws -> AVAudioFile {
        do { return try AVAudioFile(forReading: source) } catch { throw SliceError.unreadable(source, error) }
    }
    private static func sliceNow(_ source: URL, every seconds: TimeInterval, into directory: URL, window: TimeInterval) throws -> [Slice] {
        let probe = try openInput(source), format = probe.processingFormat, rate = format.sampleRate
        guard probe.length > 0, rate > 0 else { throw SliceError.unreadable(source, nil) }
        guard Double(probe.length) / rate > seconds else { return [Slice(url: source, offset: 0)] }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blockFrames = AVAudioFrameCount(rate), size = max(1, Int(rate / 10))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames) else { throw SliceError.unreadable(source, nil) }
        let ends = cuts(levels: try levels(of: probe, buffer: buffer, size: size, source: source), bucket: Double(size) / rate, every: seconds, window: window)
            .map { AVAudioFramePosition(($0 * rate).rounded()) } + [probe.length]
        let file = try openInput(source)
        var slices: [Slice] = []
        for (index, end) in ends.enumerated() {
            guard file.framePosition < file.length else { break }
            let start = file.framePosition, url = directory.appendingPathComponent("slice-\(String(format: "%03d", index)).m4a")
            try? FileManager.default.removeItem(at: url)
            var settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: format.channelCount, AVEncoderBitRateKey: bitRate(sampleRate: rate, channels: format.channelCount)]
            let output: AVAudioFile
            do { output = try AVAudioFile(forWriting: url, settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved) }
            catch {
                settings[AVEncoderBitRateKey] = nil
                try? FileManager.default.removeItem(at: url)
                do { output = try AVAudioFile(forWriting: url, settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved) }
                catch { throw SliceError.unwritable(url, error) }
            }
            let sliceFrames = end - start
            var written: AVAudioFramePosition = 0
            while written < sliceFrames, file.framePosition < file.length {
                let wanted = AVAudioFrameCount(min(AVAudioFramePosition(blockFrames), sliceFrames - written))
                buffer.frameLength = 0
                do { try file.read(into: buffer, frameCount: wanted) } catch { throw SliceError.unreadable(source, error) }
                guard buffer.frameLength > 0 else { break }
                do { try output.write(from: buffer) } catch { throw SliceError.unwritable(url, error) }
                written += AVAudioFramePosition(buffer.frameLength)
            }
            guard written > 0 else {
                try? FileManager.default.removeItem(at: url)
                break
            }
            slices.append(Slice(url: url, offset: Double(start) / rate))
        }
        return slices
    }
    private static func levels(of file: AVAudioFile, buffer: AVAudioPCMBuffer, size: Int, source: URL) throws -> [Float] {
        let channels = Int(file.processingFormat.channelCount)
        var levels: [Float] = [], sum: Float = 0, count = 0
        while file.framePosition < file.length {
            buffer.frameLength = 0
            do { try file.read(into: buffer, frameCount: buffer.frameCapacity) } catch { throw SliceError.unreadable(source, error) }
            guard buffer.frameLength > 0, let data = buffer.floatChannelData else { break }
            for frame in 0..<Int(buffer.frameLength) {
                for channel in 0..<channels { sum += data[channel][frame] * data[channel][frame] }
                count += 1
                if count == size {
                    levels.append((sum / Float(size * channels)).squareRoot())
                    (sum, count) = (0, 0)
                }
            }
        }
        if count > 0 { levels.append((sum / Float(count * channels)).squareRoot()) }
        return levels
    }
}
