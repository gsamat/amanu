import AVFoundation
import Foundation
import Testing

@testable import amanu

/// Where a long meeting is cut, and what its pieces are sent with — against
/// real audio files and a stub of the API, so the whole path a meeting over
/// five minutes takes runs without a key or a network.
struct SlicedTranscriptionTests {
    private static func speech(seconds: Double, gaps: [Double], in dir: URL) throws -> URL {
        let url = dir.appendingPathComponent("mixed.caf")
        try TestAudio.write(to: url, seconds: seconds) { _, frame in
            let t = Double(frame) / 48_000
            return gaps.contains { t >= $0 && t < $0 + 2 } ? 0 : 0.3 * Float(sin(2 * .pi * 220 * t))
        }
        return url
    }

    private static func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-sliced-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func stream(_ speakers: [String], done: Bool = true) -> String {
        speakers.enumerated().map { index, speaker in
            #"data: {"type":"transcript.text.segment","text":"x","speaker":"\#(speaker)","start":\#(index * 4),"end":\#(index * 4 + 3)}"# + "\n\n"
        }.joined() + (done ? "data: {\"type\":\"transcript.text.done\",\"text\":\"x\"}\n\ndata: [DONE]\n\n" : "")
    }

    @Test("Each cut lands in the last pause before the limit")
    func cutsFindThePause() {
        var levels = [Float](repeating: 0.3, count: 1500)
        for gap in [400, 550, 1100] { for index in gap..<gap + 20 { levels[index] = 0 } }

        let cuts = AudioSlicer.cuts(levels: levels, bucket: 0.1, every: 60, window: 30)
        #expect(cuts.count == 2)
        #expect((55...57).contains(cuts[0]))
        #expect((110...112).contains(cuts[1]))
    }

    @Test("Without a pause, each cut lands at the limit and avoids tiny trailing fragments")
    func cutsWithoutPause() {
        let cuts = AudioSlicer.cuts(
            levels: [Float](repeating: 0.3, count: 3000), bucket: 0.1, every: 130, window: 30)
        #expect(cuts.map { $0.rounded() } == [130, 260])
        #expect(AudioSlicer.cuts(levels: [0.3, 0.3], bucket: 0.1, every: 60, window: 30).isEmpty)
        #expect(AudioSlicer.cuts(levels: [], bucket: 0.1, every: 60, window: 30).isEmpty)

        // 300.2 seconds with a 300 s limit must pull the cut back so the final
        // slice is at least 5 s long instead of a 0.2 s stub rejected by OpenAI.
        let nearBoundary = AudioSlicer.cuts(
            levels: [Float](repeating: 0.3, count: 3002), bucket: 0.1, every: 300, window: 30)
        #expect(nearBoundary.count == 1)
        #expect(300.2 - nearBoundary[0] >= 5.0)
    }

    @Test("A voice sample is a 16 kHz mono WAV of the asked-for length")
    func clip() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let wav = try AudioClip.wav(
            from: try Self.speech(seconds: 20, gaps: [], in: dir), start: 5, length: 3)
        let url = dir.appendingPathComponent("clip.wav")
        try wav.write(to: url)
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 16_000)
        #expect(file.fileFormat.channelCount == 1)
        #expect(abs(Double(file.length) - 48_000) < 1_000)
    }

    @Test("A stereo voice sample downmixes the right channel instead of outputting silence")
    func stereoClipKeepsRightChannel() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stereo = dir.appendingPathComponent("stereo.caf")
        let frames = 4 * 48_000
        let left = [Float](repeating: 0, count: frames)
        let right = (0..<frames).map { 0.4 * Float(sin(2 * .pi * 440 * Double($0) / 48_000)) }
        try TestAudio.write(to: stereo, sampleRate: 48_000, samples: [left, right])

        let wav = try AudioClip.wav(from: stereo, start: 0.5, length: 2.5, minimumDuration: 2.05)
        let url = dir.appendingPathComponent("clip-stereo.wav")
        try wav.write(to: url)
        let file = try AVAudioFile(forReading: url)
        let buffer = try #require(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        #expect(try #require(AudioLevel.peak(of: buffer)) > 0.1)
    }

    @Test("A voice sample truncated below OpenAI's minimum duration is rejected")
    func shortClipIsRejected() throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = try Self.speech(seconds: 5, gaps: [], in: dir)
        #expect(throws: AudioClip.ClipError.self) {
            _ = try AudioClip.wav(from: audio, start: 3.5, length: 4, minimumDuration: 2.05)
        }
    }

    @Test("A long meeting is sent in pieces whose speakers carry over")
    func slicedMeeting() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = try Self.speech(seconds: 150, gaps: [55, 110], in: dir)

        let stub = StubHTTP { _, count in
            .json(200, count == 1 ? Self.stream(["A"]) : Self.stream(["1A", "B"]))
        }
        let engine = try OpenAITranscriptionEngine(
            durationLimit: 60, apiKey: "test-key", session: stub.session, retry: .once)
        let segments = try await engine.transcribe(audio)

        #expect(stub.requests.count == 3)
        #expect(segments.map(\.speaker) == ["1A", "1A", "2B", "1A", "3B"])
        #expect((55...57).contains(segments[1].start))
        #expect((110...112).contains(segments[3].start))
        #expect(!FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("openai-slices").path))
    }

    @Test("A piece whose answer stops short is asked for again, three times at most")
    func truncatedPiece() async throws {
        let dir = try Self.folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = try Self.speech(seconds: 100, gaps: [48], in: dir)

        let retried = StubHTTP { _, count in .json(200, Self.stream(["A"], done: count != 2)) }
        let segments = try await OpenAITranscriptionEngine(
            durationLimit: 60, apiKey: "test-key", session: retried.session, retry: .once
        ).transcribe(audio)
        #expect(retried.requests.count == 3)
        #expect(segments.map(\.speaker) == ["1A", "2A"])

        let never = StubHTTP { _, _ in .json(200, Self.stream(["A"], done: false)) }
        let engine = try OpenAITranscriptionEngine(
            apiKey: "test-key", session: never.session, retry: .once)
        await #expect(throws: CloudHTTP.Failure.self) { try await engine.transcribe(audio) }
        #expect(never.requests.count == OpenAITranscriptionEngine.streamAttempts)
    }
}
