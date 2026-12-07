import AVFoundation
import Foundation

final class AudioTrackReader: @unchecked Sendable {
    enum ReadError: Error, CustomStringConvertible {
        case unreadable(URL, Error?), empty(URL), unsupported(URL), failed(URL, Error)
        var description: String {
            switch self {
            case .unreadable(let url, let error): "can't read \(url.lastPathComponent)\(error.map { ": \($0)" } ?? "")"
            case .empty(let url): "\(url.lastPathComponent) is empty"
            case .unsupported(let url): "can't convert \(url.lastPathComponent)"
            case .failed(let url, let error): "reading \(url.lastPathComponent) failed partway: \(error)"
            }
        }
    }
    let url: URL, sourceRate: Double, start: AVAudioFramePosition, length: AVAudioFramePosition
    private(set) var spent = false
    private let file: AVAudioFile, converter: AVAudioConverter, staging: AVAudioPCMBuffer, format: AVAudioFormat
    private var pendingError: Error?
    init(url: URL, rate: Double? = nil, offset: TimeInterval = 0) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { throw ReadError.unreadable(url, nil) }
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw ReadError.unreadable(url, error) }
        guard file.length > 0 else { throw ReadError.empty(url) }
        let input = file.processingFormat, rate = rate ?? input.sampleRate
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: input, to: format),
              let staging = AVAudioPCMBuffer(pcmFormat: input, frameCapacity: AVAudioFrameCount(input.sampleRate)) else { throw ReadError.unsupported(url) }
        converter.downmix = true
        self.url = url
        self.file = file
        self.converter = converter
        self.staging = staging
        self.format = format
        sourceRate = input.sampleRate
        start = AVAudioFramePosition((max(0, offset) * rate).rounded())
        length = AVAudioFramePosition((Double(file.length) * rate / input.sampleRate).rounded(.up))
    }
    func next(_ frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer? {
        guard !spent, frames > 0 else { return nil }
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { throw ReadError.unsupported(url) }
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { [self] _, status in
            guard file.framePosition < file.length else {
                status.pointee = .endOfStream
                return nil
            }
            staging.frameLength = 0
            do { try file.read(into: staging) } catch {
                pendingError = error
                status.pointee = .endOfStream
                return nil
            }
            guard staging.frameLength > 0 else {
                pendingError = ReadError.failed(url, CocoaError(.fileReadCorruptFile))
                status.pointee = .endOfStream
                return nil
            }
            status.pointee = .haveData
            return staging
        }
        if let pendingError {
            spent = true
            throw ReadError.failed(url, pendingError)
        }
        if status == .error {
            spent = true
            throw ReadError.failed(url, error ?? CocoaError(.fileReadUnknown))
        }
        if status == .endOfStream { spent = true }
        return out.frameLength > 0 ? out : nil
    }
    func read(into destination: UnsafeMutablePointer<Float>, frames: AVAudioFrameCount, at position: AVAudioFramePosition, adding: Bool = false) throws -> Int {
        let count = Int(frames), lead = Int(max(0, start - position))
        guard lead < count else { return 0 }
        var filled = lead
        while filled < count, let chunk = try next(AVAudioFrameCount(count - filled)) {
            let samples = chunk.floatChannelData![0], n = Int(chunk.frameLength)
            if adding { for i in 0..<n { destination[filled + i] += samples[i] } }
            else { destination.advanced(by: filled).update(from: samples, count: n) }
            filled += n
        }
        return filled > lead ? filled : 0
    }
}
