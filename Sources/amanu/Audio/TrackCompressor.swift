import AVFoundation
import Foundation

enum TrackCompressor {
    private static let derivedAudio = ["mixed.m4a", "mixed.tmp.m4a", "multichannel.m4a", "multichannel.tmp.m4a"]

    enum CompressionError: Error, CustomStringConvertible {
        case unreadable(URL), tooShort(source: Int64, encoded: Int64), noUsableTracks
        var description: String {
            switch self {
            case .unreadable(let url): "can't read \(url.lastPathComponent)"
            case .tooShort(let source, let encoded): "encoded \(encoded) of \(source) frames"
            case .noUsableTracks: "no readable audio tracks"
            }
        }
    }
    struct StereoTrack: Sendable { let url: URL, offsetMs: Int }

    static func settle(sessionDir dir: URL, keepAudio: Bool = Config.keepAudio()) { if keepAudio { compress(sessionDir: dir) } else { discard(sessionDir: dir) } }

    static func discard(sessionDir dir: URL) {
        let fm = FileManager.default
        let named = (SessionState.read(dir)?["files"] as? [String: String])?.values.flatMap { name -> [String] in
            let stem = (name as NSString).deletingPathExtension
            return [name, "\(stem).caf", "\(stem).m4a"]
        } ?? []
        var freed: Int64 = 0, removed = 0
        for name in Set(derivedAudio + ["audio.m4a", "audio.tmp.m4a"] + named).sorted() {
            let url = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: url.path) else { continue }
            let bytes = size(of: url)
            do {
                try fm.removeItem(at: url)
                (freed, removed) = (freed + bytes, removed + 1)
            } catch { appendSessionLog("couldn't delete \(name): \(error)", to: dir) }
        }
        guard removed > 0 else { return }
        SessionState.update(dir, with: ["audio_discarded": true])
        appendSessionLog("audio discarded — \(mb(freed)) freed (keep_audio is off)", to: dir)
    }

    static func compress(sessionDir dir: URL) {
        let fm = FileManager.default
        func path(_ name: String) -> URL { dir.appendingPathComponent(name) }
        func log(_ message: String) { appendSessionLog(message, to: dir) }
        guard let data = try? Data(contentsOf: path("meta.json")), let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = meta["files"] as? [String: String] else { return log("compression skipped — can't read meta.json") }
        if let source = files["source"], source.lowercased().hasSuffix(".m4a"), fm.fileExists(atPath: path(source).path) {
            SessionState.update(dir, with: ["compressed": true])
            return log("imported audio already archived → \(source)")
        }
        if files["mic"] == "audio.m4a", files["system"] == "audio.m4a", fm.fileExists(atPath: path("audio.m4a").path) { return removeLeftovers(in: dir, meta: meta, log: log) }
        let offsets = meta["start_offset_ms"] as? [String: Int] ?? [:], archive = path("audio.m4a"), temporary = path("audio.tmp.m4a")
        func track(_ key: String) -> StereoTrack? { files[key].map { StereoTrack(url: path($0), offsetMs: offsets[key] ?? 0) } }
        let saved: String
        do { saved = try encodeStereo(mic: track("mic"), system: track("system"), to: temporary) }
        catch {
            try? fm.removeItem(at: temporary)
            return log("compression failed, keeping the originals: \(error)")
        }
        do {
            try? fm.removeItem(at: archive)
            try fm.moveItem(at: temporary, to: archive)
        } catch {
            try? fm.removeItem(at: temporary)
            return log("couldn't put audio.m4a in place, keeping the originals: \(error)")
        }
        do {
            try SessionState.amend(dir, with: [
                "files": ["mic": "audio.m4a", "system": "audio.m4a"], "archived_from": files, "audio_channels": ["mic": 0, "system": 1],
                "recorded_start_offset_ms": meta["start_offset_ms"], "start_offset_ms": ["mic": 0, "system": 0], "compressed": true,
            ])
        } catch {
            try? fm.removeItem(at: archive)
            return log("couldn't rewrite meta.json (\(error)) — keeping the originals")
        }
        for name in Set(files.values).union(derivedAudio) where name != archive.lastPathComponent { try? fm.removeItem(at: path(name)) }
        log("archived mic left + system right → audio.m4a (\(saved))")
    }

    private static func removeLeftovers(in dir: URL, meta: [String: Any], log: (String) -> Void) {
        let fm = FileManager.default
        let originals = (meta["archived_from"] as? [String: String]).map { Array($0.values) } ?? ["mic.caf", "system.caf"]
        let leftovers = Set(originals + derivedAudio + ["audio.tmp.m4a"]).filter { $0 != "audio.m4a" && fm.fileExists(atPath: dir.appendingPathComponent($0).path) }.sorted()
        guard !leftovers.isEmpty else { return }
        guard let archive = try? AVAudioFile(forReading: dir.appendingPathComponent("audio.m4a")), archive.processingFormat.channelCount == 2, archive.length > 0 else {
            return log("audio.m4a can't be read — keeping \(leftovers.joined(separator: ", "))")
        }
        let freed = leftovers.reduce(Int64(0)) { total, name in
            let url = dir.appendingPathComponent(name), bytes = size(of: url)
            return (try? fm.removeItem(at: url)) != nil ? total + bytes : total
        }
        log("finished an interrupted compression — \(mb(freed)) of originals removed")
    }

    static func encodeStereo(mic: StereoTrack?, system: StereoTrack?, to destination: URL) throws -> String {
        let fm = FileManager.default
        func probe(_ track: StereoTrack?) throws -> AudioTrackReader? {
            guard let track, fm.fileExists(atPath: track.url.path) else { return nil }
            do { return try AudioTrackReader(url: track.url) }
            catch AudioTrackReader.ReadError.empty { return nil }
            catch { throw CompressionError.unreadable(track.url) }
        }
        let (micProbe, systemProbe) = (try probe(mic), try probe(system))
        guard let rate = [micProbe, systemProbe].compactMap({ $0?.sourceRate }).max(),
              let stereo = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false) else { throw CompressionError.noUsableTracks }
        func open(_ track: StereoTrack?, _ probed: AudioTrackReader?) throws -> AudioTrackReader? {
            try probed != nil ? track.map { try AudioTrackReader(url: $0.url, rate: rate, offset: Double($0.offsetMs) / 1000) } : nil
        }
        let micReader = try open(mic, micProbe), systemReader = try open(system, systemProbe)
        let readers = [micReader, systemReader].compactMap { $0 }, totalFrames = readers.map { $0.start + $0.length }.max()!, blockFrames = AVAudioFrameCount(rate)
        try? fm.removeItem(at: destination)
        try {
            let output = try AVAudioFile(forWriting: destination, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: rate < 32_000 ? 64_000 : 128_000], commonFormat: .pcmFormatFloat32, interleaved: false)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: blockFrames) else { throw CompressionError.noUsableTracks }
            var position: AVAudioFramePosition = 0
            while position < totalFrames {
                let count = AVAudioFrameCount(min(AVAudioFramePosition(blockFrames), totalFrames - position))
                buffer.frameLength = count
                for (ch, reader) in [(0, micReader), (1, systemReader)] {
                    buffer.floatChannelData![ch].update(repeating: 0, count: Int(count))
                    _ = try reader?.read(into: buffer.floatChannelData![ch], frames: count, at: position)
                }
                try output.write(from: buffer)
                position += AVAudioFramePosition(count)
            }
        }()
        let encoded = try AVAudioFile(forReading: destination)
        guard encoded.processingFormat.channelCount == 2, Double(encoded.length) >= Double(totalFrames) * 0.99 else { throw CompressionError.tooShort(source: totalFrames, encoded: encoded.length) }
        return "\(mb(readers.reduce(Int64(0)) { $0 + size(of: $1.url) })) → \(mb(size(of: destination)))"
    }

    private static func size(of url: URL) -> Int64 { (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64 ?? 0 }
    private static func mb(_ bytes: Int64) -> String { String(format: "%.1f MB", Double(bytes) / 1_048_576) }
}
