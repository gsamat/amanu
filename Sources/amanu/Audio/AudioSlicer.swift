import AVFoundation
import Foundation

/// Cuts one audio file into consecutive pieces small enough to upload, each
/// cut in a pause rather than through a word.
///
/// This exists for OpenAI, which refuses anything over 25 MB or, for the
/// diarizing model, over 1400 seconds per request. Nobody should have to know
/// that, so the engine slices, transcribes each piece, and shifts
/// the timings back onto the session's clock; the transcript comes out looking
/// like one pass.
///
/// The pieces are written frame by frame through `AVAudioFile` rather than by
/// `AVAssetExportSession`, for the reason `AudioMixer` explains at length: the
/// export path makes macOS ask for Photos and Music access, which is an
/// absurd thing for a meeting recorder to do.
enum AudioSlicer {
    struct Slice: Sendable {
        let url: URL
        /// Where this piece starts in the source, in seconds. What gets added
        /// back to every timestamp the engine returns for it.
        let offset: TimeInterval
    }

    enum SliceError: Error, CustomStringConvertible {
        case unreadable(URL, Error?)
        case unwritable(URL, Error)

        var description: String {
            switch self {
            case .unreadable(let url, let error):
                return "can't read \(url.lastPathComponent)"
                    + (error.map { ": \($0)" } ?? "")
            case .unwritable(let url, let error):
                return "can't write \(url.lastPathComponent): \(error)"
            }
        }
    }

    /// Split `source` into pieces of at most `seconds` each, written into
    /// `directory`, each cut at the quietest moment in the last `window`
    /// seconds before the limit. A source already short enough is not copied
    /// — the single slice points at the original file, so the common case
    /// touches no disk.
    static func slice(
        _ source: URL,
        every seconds: TimeInterval,
        into directory: URL,
        window: TimeInterval = 30
    ) async throws -> [Slice] {
        try await Task.detached(priority: .utility) {
            try sliceNow(source, every: seconds, into: directory, window: window)
        }.value
    }

    /// Default mono AAC bitrate used when estimating re-encoded slice size.
    static let encodedBitRate = 64_000

    /// Bitrate per channel for AAC slicing, matching `TrackCompressor` so low-
    /// rate mono tracks (such as 16 kHz echo-cancelled audio) are accepted by
    /// Apple's AAC encoder.
    static func bitRate(sampleRate: Double, channels: UInt32) -> Int {
        (sampleRate < 32_000 ? 32_000 : 64_000) * Int(max(1, channels))
    }

    /// How long each piece may be to stay under `limit` bytes and
    /// `maxDuration` seconds. Returns nil when the whole thing already fits.
    static func sliceLength(
        bytes: Int64,
        duration: TimeInterval,
        limit: Int64,
        maxDuration: TimeInterval = .infinity,
        margin: Double = 0.85,
        minimumBytesPerSecond: Double = 0
    ) -> TimeInterval? {
        guard bytes > limit || duration > maxDuration, duration > 0, bytes > 0 else { return nil }
        let allowed = Double(limit) * margin
        let floorRate = minimumBytesPerSecond > 0
            ? minimumBytesPerSecond
            : Double(encodedBitRate) / 8
        let bytesPerSecond = max(Double(bytes) / duration, floorRate)
        let seconds = min(maxDuration, allowed / bytesPerSecond)
        // Never below a minute: a limit that small means the numbers are wrong,
        // and hundreds of tiny uploads is not a better failure than one refusal.
        return max(60, seconds)
    }

    /// Where to cut a recording of `levels` (RMS per `bucket` seconds) so no
    /// piece is longer than `seconds`: at the quietest moment of the last
    /// `window` before each limit, the latest of equals, while avoiding tiny
    /// trailing fragments (< 5 s) that cloud APIs reject as too short.
    static func cuts(
        levels: [Float], bucket: TimeInterval, every seconds: TimeInterval, window: TimeInterval
    ) -> [TimeInterval] {
        guard !levels.isEmpty, bucket > 0, seconds > bucket else { return [] }
        let duration = Double(levels.count) * bucket
        let half = Int((0.25 / bucket).rounded())
        let minimumTail = min(5.0, seconds * 0.25)
        var cuts: [TimeInterval] = []
        var start: TimeInterval = 0
        while duration - start > seconds {
            let startBucket = Int((start / bucket).rounded(.down))
            let last = min(levels.count - 1, Int(((start + seconds) / bucket).rounded(.down)))
            let maxAllowed = min(last, Int(((duration - minimumTail) / bucket).rounded(.down)))
            let effectiveLast = maxAllowed > startBucket ? maxAllowed : last
            guard effectiveLast > startBucket else { break }
            let first = max(
                Int(((start + seconds - max(0, window)) / bucket).rounded(.up)),
                startBucket + 1)
            let clampedFirst = min(first, effectiveLast)
            var best = effectiveLast
            var quietest = Float.greatestFiniteMagnitude
            for index in stride(from: effectiveLast, through: clampedFirst, by: -1) {
                let lo = max(0, index - half)
                let hi = min(levels.count, index + half + 1)
                guard hi > lo else { continue }
                let around = levels[lo..<hi]
                let level = around.reduce(0, +) / Float(around.count)
                if level < quietest { (quietest, best) = (level, index) }
            }
            let nextStart = Double(best) * bucket
            guard nextStart > start else { break }
            start = nextStart
            cuts.append(start)
        }
        return cuts
    }

    // MARK: -

    private static func sliceNow(
        _ source: URL,
        every seconds: TimeInterval,
        into directory: URL,
        window: TimeInterval
    ) throws -> [Slice] {
        let probe: AVAudioFile
        do {
            probe = try AVAudioFile(forReading: source)
        } catch {
            throw SliceError.unreadable(source, error)
        }
        let format = probe.processingFormat
        let rate = format.sampleRate
        guard probe.length > 0, rate > 0 else { throw SliceError.unreadable(source, nil) }

        let duration = Double(probe.length) / rate
        guard duration > seconds else { return [Slice(url: source, offset: 0)] }

        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)

        let blockFrames = AVAudioFrameCount(rate)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames) else {
            throw SliceError.unreadable(source, nil)
        }
        let size = max(1, Int(rate / 10))
        let bucket = Double(size) / rate
        let ends = cuts(
            levels: try levels(of: probe, buffer: buffer, size: size, source: source),
            bucket: bucket, every: seconds, window: window
        ).map { AVAudioFramePosition(($0 * rate).rounded()) } + [probe.length]

        // Reopen for the slice pass instead of seeking framePosition = 0 on AAC.
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: source)
        } catch {
            throw SliceError.unreadable(source, error)
        }

        var slices: [Slice] = []
        var index = 0
        while index < ends.count, file.framePosition < file.length {
            let start = file.framePosition
            let url = directory.appendingPathComponent(
                "slice-\(String(format: "%03d", index)).m4a")
            try? FileManager.default.removeItem(at: url)

            var settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: rate,
                AVNumberOfChannelsKey: format.channelCount,
                AVEncoderBitRateKey: bitRate(sampleRate: rate, channels: format.channelCount),
            ]
            let output: AVAudioFile
            do {
                output = try AVAudioFile(
                    forWriting: url, settings: settings,
                    commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            } catch {
                settings[AVEncoderBitRateKey] = nil
                try? FileManager.default.removeItem(at: url)
                do {
                    output = try AVAudioFile(
                        forWriting: url, settings: settings,
                        commonFormat: format.commonFormat, interleaved: format.isInterleaved)
                } catch {
                    throw SliceError.unwritable(url, error)
                }
            }

            let sliceFrames = ends[index] - start
            var written: AVAudioFramePosition = 0
            while written < sliceFrames, file.framePosition < file.length {
                let wanted = AVAudioFrameCount(min(
                    AVAudioFramePosition(blockFrames), sliceFrames - written))
                buffer.frameLength = 0
                do {
                    try file.read(into: buffer, frameCount: wanted)
                } catch {
                    throw SliceError.unreadable(source, error)
                }
                guard buffer.frameLength > 0 else { break }
                do {
                    try output.write(from: buffer)
                } catch {
                    throw SliceError.unwritable(url, error)
                }
                written += AVAudioFramePosition(buffer.frameLength)
            }

            guard written > 0 else {
                try? FileManager.default.removeItem(at: url)
                break
            }
            slices.append(Slice(url: url, offset: Double(start) / rate))
            index += 1
        }
        return slices
    }

    /// RMS of every `size` frames of `file`, all channels together.
    private static func levels(
        of file: AVAudioFile, buffer: AVAudioPCMBuffer, size: Int, source: URL
    ) throws -> [Float] {
        let channels = Int(file.processingFormat.channelCount)
        var levels: [Float] = []
        var sum: Float = 0
        var count = 0
        while file.framePosition < file.length {
            buffer.frameLength = 0
            do {
                try file.read(into: buffer, frameCount: buffer.frameCapacity)
            } catch {
                throw SliceError.unreadable(source, error)
            }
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
