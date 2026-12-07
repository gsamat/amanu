import AVFoundation
import Foundation

enum AudioMixer {
    struct Track: Sendable { let url: URL, offset: TimeInterval }
    enum MixError: Error, CustomStringConvertible {
        case noUsableTracks, outputUnavailable(Error)
        var description: String {
            switch self {
            case .noUsableTracks: "no readable audio tracks to mix"
            case .outputUnavailable(let error): "couldn't open the mix for writing: \(error)"
            }
        }
    }
    static func mix(_ tracks: [Track], to output: URL) async throws {
        try await Task.detached(priority: .utility) { try mixNow(tracks, to: output) }.value
    }
    static func temporary(for output: URL) -> URL { output.deletingPathExtension().appendingPathExtension("tmp.m4a") }
    private static func mixNow(_ tracks: [Track], to output: URL) throws {
        let fm = FileManager.default
        let present = try tracks.compactMap { track -> (Track, Double)? in
            guard fm.fileExists(atPath: track.url.path) else { return nil }
            do { return (track, try AudioTrackReader(url: track.url).sourceRate) } catch AudioTrackReader.ReadError.empty { return nil }
        }
        guard let rate = present.map(\.1).max(), let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false) else { throw MixError.noUsableTracks }
        let readers = try present.map { try AudioTrackReader(url: $0.0.url, rate: rate, offset: $0.0.offset) }, tmp = temporary(for: output)
        try? fm.removeItem(at: tmp)
        do {
            try write(readers, format: format, blockFrames: AVAudioFrameCount(rate), to: tmp)
            try? fm.removeItem(at: output)
            try fm.moveItem(at: tmp, to: output)
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }
    private static func write(_ readers: [AudioTrackReader], format: AVAudioFormat, blockFrames: AVAudioFrameCount, to url: URL) throws {
        guard let first = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames),
              let second = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames),
              let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: blockFrames) else { throw MixError.noUsableTracks }
        silence.frameLength = blockFrames
        silence.floatChannelData![0].update(repeating: 0, count: Int(blockFrames))
        let file: AVAudioFile
        do { file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: format.sampleRate, AVNumberOfChannelsKey: 1], commonFormat: .pcmFormatFloat32, interleaved: false) }
        catch { throw MixError.outputUnavailable(error) }
        var work = first, pending: AVAudioPCMBuffer? = nil, pendingFrames = 0, gap = 0, position: AVAudioFramePosition = 0
        while readers.contains(where: { !$0.spent }) {
            let mixed = work.floatChannelData![0]
            mixed.update(repeating: 0, count: Int(blockFrames))
            var filled = 0
            for reader in readers where !reader.spent { filled = max(filled, try reader.read(into: mixed, frames: blockFrames, at: position, adding: true)) }
            position += AVAudioFramePosition(blockFrames)
            guard filled > 0 else {
                gap += 1
                continue
            }
            for i in 0..<filled { mixed[i] = min(1, max(-1, mixed[i])) }
            var free = work === first ? second : first
            if let held = pending {
                held.frameLength = blockFrames
                try file.write(from: held)
                free = held
            }
            for _ in 0..<gap { try file.write(from: silence) }
            (gap, pending, pendingFrames, work) = (0, work, filled, free)
        }
        if let held = pending, pendingFrames > 0 {
            held.frameLength = AVAudioFrameCount(pendingFrames)
            try file.write(from: held)
        }
    }
}
