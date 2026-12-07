@preconcurrency import AVFoundation
import Foundation

protocol MediaNormalizing: Sendable {
    func probe(_ source: URL) async throws -> MediaNormalizer.Probe
    func normalize(_ source: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws
}

struct MediaNormalizer: MediaNormalizing, Sendable {
    struct Probe: Sendable { let duration: TimeInterval, sourceBytes: Int64 }
    enum NormalizationError: Error, CustomStringConvertible {
        case noAudioTrack(URL), invalidDuration(URL), unreadable(URL, Error?), unwritable(URL, Error?)
        var description: String {
            switch self {
            case .noAudioTrack(let url): "\(url.lastPathComponent) has no audio track"
            case .invalidDuration(let url): "\(url.lastPathComponent) has no playable duration"
            case .unreadable(let url, let error): "can't read \(url.lastPathComponent)" + (error.map { ": \($0)" } ?? "")
            case .unwritable(let url, let error): "can't write \(url.lastPathComponent)" + (error.map { ": \($0)" } ?? "")
            }
        }
    }

    private static let aacSampleRates: [Double] = [8_000, 11_025, 12_000, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000]
    static func outputSampleRate(for rate: Double) -> Double { aacSampleRates.first { $0 >= rate } ?? aacSampleRates.last! }
    private static func aacSettings(sampleRate: Double, channels: Any) -> [String: Any] { [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channels] }

    func probe(_ source: URL) async throws -> Probe {
        let (_, _, duration) = try await loadAsset(source)
        return Probe(duration: duration, sourceBytes: Int64((try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
    }
    func normalize(_ source: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        if let input = try? AVAudioFile(forReading: source), input.length > 0, input.processingFormat.channelCount == 1,
           Self.outputSampleRate(for: input.processingFormat.sampleRate) == input.processingFormat.sampleRate {
            return try await Self.runDetached(cleaning: destination) { try await Self.writeAudioFile(input, to: destination, progress: progress) }
        }
        let (asset, track, duration) = try await loadAsset(source)
        let basic = try await track.load(.formatDescriptions).first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        let sampleRate = Self.outputSampleRate(for: basic?.mSampleRate ?? 48_000)
        try await Self.runDetached(cleaning: destination, preserveNormalizationError: true) { try await Self.writeFirstTrack(track, asset: asset, duration: duration, sampleRate: sampleRate, channels: 1, to: destination, progress: progress) }
    }

    private func loadAsset(_ source: URL) async throws -> (AVURLAsset, AVAssetTrack, TimeInterval) {
        let asset = AVURLAsset(url: source)
        let tracks: [AVAssetTrack]
        do { tracks = try await asset.loadTracks(withMediaType: .audio) } catch { throw NormalizationError.unreadable(source, error) }
        guard let track = tracks.first else { throw NormalizationError.noAudioTrack(source) }
        let duration: TimeInterval
        do { duration = try await asset.load(.duration).seconds } catch { throw NormalizationError.unreadable(source, error) }
        guard duration.isFinite, duration > 0 else { throw NormalizationError.invalidDuration(source) }
        return (asset, track, duration)
    }
    private static func runDetached(cleaning destination: URL, preserveNormalizationError: Bool = false, _ body: @escaping @Sendable () async throws -> Void) async throws {
        let worker = Task.detached(priority: .utility, operation: body)
        do { try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() } } catch {
            try? FileManager.default.removeItem(at: destination)
            if error is CancellationError { throw CancellationError() }
            if preserveNormalizationError, let error = error as? NormalizationError { throw error }
            throw NormalizationError.unwritable(destination, error)
        }
    }

    private static func writeAudioFile(_ input: AVAudioFile, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        let format = input.processingFormat, channels = format.channelCount
        guard channels > 0, channels <= 2, format.sampleRate > 0 else { throw NormalizationError.unreadable(input.url, nil) }
        try? FileManager.default.removeItem(at: destination)
        let output = try AVAudioFile(forWriting: destination, settings: aacSettings(sampleRate: format.sampleRate, channels: channels), commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, format.sampleRate))) else { throw NormalizationError.unreadable(input.url, nil) }
        progress(0)
        while input.framePosition < input.length {
            try Task.checkCancellation()
            buffer.frameLength = 0
            try input.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            try output.write(from: buffer)
            progress(min(1, Double(input.framePosition) / Double(input.length)))
            await Task.yield()
        }
        try Task.checkCancellation()
        progress(1)
    }

    private static func writeFirstTrack(_ track: AVAssetTrack, asset: AVURLAsset, duration: TimeInterval, sampleRate: Double, channels: Int, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        try? FileManager.default.removeItem(at: destination)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false])
        guard reader.canAdd(output) else { throw NormalizationError.unreadable(asset.url, nil) }
        reader.add(output)
        let writer = try AVAssetWriter(url: destination, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings(sampleRate: sampleRate, channels: channels))
        guard writer.canAdd(input) else { throw NormalizationError.unwritable(destination, writer.error) }
        writer.add(input)
        guard writer.startWriting(), reader.startReading() else { throw NormalizationError.unreadable(asset.url, reader.error) }
        writer.startSession(atSourceTime: .zero)
        progress(0)
        var completed = false
        defer {
            if !completed {
                reader.cancelReading()
                writer.cancelWriting()
            }
        }
        while reader.status == .reading {
            try Task.checkCancellation()
            if !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(10))
            } else if let sample = output.copyNextSampleBuffer() {
                guard input.append(sample) else { throw NormalizationError.unwritable(destination, writer.error) }
                let seconds = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                if seconds.isFinite { progress(min(1, max(0, seconds / duration))) }
            } else {
                break
            }
        }
        if reader.status == .failed { throw NormalizationError.unreadable(asset.url, reader.error) }
        try Task.checkCancellation()
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw NormalizationError.unwritable(destination, writer.error) }
        completed = true
        progress(1)
    }
}
