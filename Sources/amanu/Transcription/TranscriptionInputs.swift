import AVFoundation
import Foundation

struct TranscriptionInputs {
    static let mixedFile = "mixed.m4a", multichannelFile = "multichannel.m4a", multichannelTemporary = "multichannel.tmp.m4a"
    static let silenceCeiling: Float = 0.001

    let session: URL, audio: URL, meta: SessionMeta, engine: TranscriptionEngine
    var diarizer: DiarizationEngine?

    func segments() async throws -> [Transcript.Segment] {
        switch engine.input {
        case .perTrack: try await perTrack()
        case .multichannel: try await multichannel()
        case .mixed: try await mixed()
        }
    }
    private static var fm: FileManager { .default }
    private func log(_ message: String) { appendSessionLog(message, to: session) }
    private func audioURL(_ name: String) -> URL { audio.appendingPathComponent(name) }
    private var sharedArchive: Bool { meta.tracks.count == 2 && meta.tracks.allSatisfy { $0.file == meta.tracks[0].file && $0.channel != nil } }
    private static func missingFile(_ url: URL) -> Error { CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path]) }
    private static func makeSegments(_ segments: [TranscriptSegment], offset: TimeInterval = 0, speaker: (Int, TranscriptSegment) -> String) -> [Transcript.Segment] {
        segments.enumerated().map { Transcript.Segment(speaker: speaker($0, $1), start_ms: Int(($1.start + offset) * 1000), end_ms: Int(($1.end + offset) * 1000), text: $1.text) }
    }
    func multichannel() async throws -> [Transcript.Segment] {
        if meta.isSingleSource, let source = meta.tracks.first {
            log("transcribing \(source.file) (\(engine.name))")
            return Self.makeSegments(try await engine.transcribe(audioURL(source.file))) { _, seg in seg.speaker ?? "speaker" }
        }
        let sharedArchive = sharedArchive
        let file = audioURL(sharedArchive ? meta.tracks[0].file : Self.multichannelFile)
        if !sharedArchive && !Self.fm.fileExists(atPath: file.path) {
            let temporary = audioURL(Self.multichannelTemporary)
            let mic = meta.track(for: "me").map { TrackCompressor.StereoTrack(url: audioURL($0.file), offsetMs: $0.offsetMs) }
            let system = meta.track(for: "them").map { TrackCompressor.StereoTrack(url: audioURL($0.file), offsetMs: $0.offsetMs) }
            log("aligning tracks → \(Self.multichannelFile)")
            do {
                try await Task.detached(priority: .utility) {
                    _ = try TrackCompressor.encodeStereo(mic: mic, system: system, to: temporary)
                    try? FileManager.default.removeItem(at: file)
                    try FileManager.default.moveItem(at: temporary, to: file)
                }.value
            } catch {
                try? Self.fm.removeItem(at: temporary)
                throw error
            }
        }
        log("transcribing \(file.lastPathComponent) (\(engine.name))")
        return MultichannelSpeakerLabels.map(try await engine.transcribe(file))
    }
    func perTrack() async throws -> [Transcript.Segment] {
        let missing = meta.tracks.filter { $0.channel == nil && !Self.fm.fileExists(atPath: audioURL($0.file).path) }
        let heard = meta.tracks.contains { track in
            let url = audioURL(track.file)
            return Self.fm.fileExists(atPath: url.path) && (track.channel != nil || !Self.holdsNoAudio(url))
        }
        if let gone = missing.first, !heard { throw Self.missingFile(audioURL(gone.file)) }
        var merged: [Transcript.Segment] = []
        for track in meta.tracks {
            let storedAudio = audioURL(track.file)
            if track.channel == nil, missing.contains(where: { $0.file == track.file }) {
                log("\(track.file) is not in the folder — \(track.speaker) is silent in this recording")
                continue
            }
            guard Self.fm.fileExists(atPath: storedAudio.path) else { throw Self.missingFile(storedAudio) }
            if track.channel == nil, Self.holdsNoAudio(storedAudio) {
                log("\(track.file) holds no audio — \(track.speaker) is silent in this recording")
                continue
            }
            var file = storedAudio, temporary: URL?
            defer { if let temporary { try? Self.fm.removeItem(at: temporary) } }
            if let channel = track.channel {
                let extracted = Self.fm.temporaryDirectory.appendingPathComponent("amanu-\(UUID().uuidString)-channel-\(channel).m4a")
                do {
                    try await Task.detached(priority: .utility) { try AudioChannelExtractor.extract(channel: channel, from: storedAudio, to: extracted) }.value
                    file = extracted
                    temporary = extracted
                } catch {
                    try? Self.fm.removeItem(at: extracted)
                    log("could not extract \(track.speaker) channel in \(track.file): \(error)")
                    throw error
                }
            }
            let label = "\(track.file)\(track.channel.map { " channel \($0)" } ?? "")"
            log("transcribing \(label) (\(engine.name))")
            let candidate = file
            if await Task.detached(priority: .utility, operation: { Self.holdsOnlySilence(candidate) }).value {
                log("\(label) is digital silence — \(track.speaker) is silent in this recording")
                continue
            }
            let segments: [TranscriptSegment]
            do { segments = try await engine.transcribe(file) }
            catch {
                log("could not transcribe \(track.file): \(error)")
                throw error
            }
            var labels: [String]?
            if track.speaker == "them", !segments.isEmpty, let voices = await diarizer?.voices(in: file), !voices.isEmpty {
                labels = DiarizationAlignment.labels(for: segments, voices: voices, side: track.speaker)
                log("local diarization heard \(Set(voices.map(\.id)).count) voice(s) on \(track.file)")
            }
            merged += Self.makeSegments(segments, offset: TimeInterval(track.offsetMs) / 1000) { index, _ in labels?[index] ?? track.speaker }
        }
        return merged
    }
    static func holdsNoAudio(_ url: URL) -> Bool {
        ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) == 0 || (try? AVAudioFile(forReading: url))?.length == 0
    }
    static func holdsOnlySilence(_ url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url), file.length > 0, file.length <= Int64(UInt32.max),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48_000) else { return false }
        while file.framePosition < file.length {
            buffer.frameLength = 0
            guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0, let peak = AudioLevel.peak(of: buffer), peak < silenceCeiling else { return false }
        }
        return true
    }
    func mixed() async throws -> [Transcript.Segment] {
        let importedSource = meta.isSingleSource ? meta.tracks.first.map { audioURL($0.file) } : nil
        let sharedArchive = sharedArchive
        let mixed = importedSource ?? audioURL(sharedArchive ? meta.tracks[0].file : Self.mixedFile)
        if importedSource == nil, !sharedArchive, !Self.fm.fileExists(atPath: mixed.path) {
            log("mixing tracks → \(Self.mixedFile)")
            try await AudioMixer.mix(meta.tracks.map { AudioMixer.Track(url: audioURL($0.file), offset: TimeInterval($0.offsetMs) / 1000) }, to: mixed)
        }
        log("transcribing \(Self.mixedFile) (\(engine.name))")
        let segments = try await engine.transcribe(mixed)
        let names = meta.track(for: "me").flatMap { mic in
            meta.track(for: "them").flatMap { SpeakerAttribution.resolve(segments: segments, mic: audioURL(mic.file), micOffset: TimeInterval(mic.offsetMs) / 1000, system: audioURL($0.file), systemOffset: TimeInterval($0.offsetMs) / 1000) }
        }
        log(names.map { "speakers: " + $0.reduce(into: [String: Int]()) { $0[$1, default: 0] += 1 }.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: ", ") } ?? "couldn't attribute speakers to tracks — keeping diarization labels")
        return Self.makeSegments(segments) { index, seg in names?[index] ?? seg.speaker ?? "speaker" }
    }
}

struct SessionMeta {
    struct Track { let file: String, speaker: String, offsetMs: Int, channel: Int? }
    let tracks: [Track], title: String?, attendees: [String], app: String?
    var isSingleSource: Bool { tracks.count == 1 && tracks[0].speaker == "speaker" }
    func track(for speaker: String) -> Track? { tracks.first { $0.speaker == speaker } }
    enum MetaError: Error, CustomStringConvertible {
        case unreadable(URL)
        var description: String { switch self { case .unreadable(let url): "can't parse \(url.path)" } }
    }
    static func read(from dir: URL) throws -> SessionMeta {
        let url = dir.appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: url), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = json["files"] as? [String: String] else { throw MetaError.unreadable(url) }
        let offsets = json["start_offset_ms"] as? [String: Int] ?? [:], channels = json["audio_channels"] as? [String: Int] ?? [:]
        let tracks = [("mic", "me"), ("system", "them"), ("source", "speaker")].compactMap { key, speaker in
            files[key].map { Track(file: $0, speaker: speaker, offsetMs: offsets[key] ?? 0, channel: channels[key]) }
        }
        let calendar = json["calendar"] as? [String: Any]
        return SessionMeta(tracks: tracks, title: (json["title"] as? String) ?? (calendar?["title"] as? String), attendees: calendar?["attendees"] as? [String] ?? [], app: json["app"] as? String)
    }
}
