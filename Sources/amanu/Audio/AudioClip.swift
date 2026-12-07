import AVFoundation
import Foundation

enum AudioClip {
    struct ClipError: Error, CustomStringConvertible {
        let description: String
    }

    static func wav(from source: URL, start: TimeInterval, length: TimeInterval, minimumDuration: TimeInterval = 0) throws -> Data {
        let file = try AVAudioFile(forReading: source)
        let input = file.processingFormat
        let first = AVAudioFramePosition(max(0, start) * input.sampleRate)
        let frames = AVAudioFrameCount(max(0, min(Double(file.length - first), length * input.sampleRate)))
        guard frames > 0, let samples = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: frames) else {
            throw ClipError(description: "the clip lies outside \(source.lastPathComponent)")
        }
        file.framePosition = first
        try file.read(into: samples, frameCount: frames)

        guard let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: input, to: output),
              let converted = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(Double(frames) * 16_000 / input.sampleRate) + 4096)
        else { throw ClipError(description: "can't convert a clip to 16 kHz") }
        if input.channelCount > 1 {
            converter.downmix = true
            if !converter.channelMap.isEmpty, converter.channelMap.allSatisfy({ $0.intValue < 0 }) {
                converter.channelMap = [0]
            }
        }
        let feed = Feed(samples)
        var failure: NSError?
        let status = converter.convert(to: converted, error: &failure) { _, state in feed.next(state) }
        guard status != .error, converted.frameLength > 0 else {
            throw ClipError(description: "can't convert a clip: \(failure.map { "\($0)" } ?? "no audio")")
        }
        let actualDuration = Double(converted.frameLength) / 16_000
        guard actualDuration >= minimumDuration else {
            throw ClipError(description: "clipped sample is too short (\(actualDuration)s)")
        }

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("amanu-voice-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try write(converted, to: url)
        return try Data(contentsOf: url)
    }

    private static func write(_ buffer: AVAudioPCMBuffer, to url: URL) throws {
        try AVAudioFile(forWriting: url, settings: buffer.format.settings, commonFormat: .pcmFormatInt16, interleaved: true).write(from: buffer)
    }

    private final class Feed: @unchecked Sendable {
        private var buffer: AVAudioPCMBuffer?
        init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }

        func next(_ state: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            guard let buffer else {
                state.pointee = .endOfStream
                return nil
            }
            self.buffer = nil
            state.pointee = .haveData
            return buffer
        }
    }
}
