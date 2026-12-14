import AVFoundation
import Foundation
import os.lock
import Testing

@testable import amanu

/// Which AssemblyAI failures are worth paying for a second time.
///
/// The queue is persistent, so a failure the engine calls temporary is
/// re-uploaded at every launch until the third attempt retires the session —
/// three uploads of the same audio to a paid API for an answer that will not
/// change.
struct AssemblyAIEngineTests {
    /// AssemblyAI returned the second utterance below for a 35-second clip.
    /// Keeping it produces transcript text almost thirty seconds after the
    /// recording ended; dropping the first would lose a real boundary phrase.
    @Test("Provider timestamps are clipped to the audio and impossible utterances are discarded")
    func timestampsStayInsideAudio() {
        let bounded = AssemblyAIEngine.boundedSegments([
            .init(start: 33.967, end: 36.967, text: "near boundary", speaker: "2A"),
            .init(start: 63.867, end: 64.047, text: "outside", speaker: "2A"),
            .init(start: -0.2, end: 0.4, text: "early", speaker: "1A"),
        ], duration: 35)

        #expect(bounded.map(\.text) == ["near boundary", "early"])
        #expect(bounded.map(\.start) == [33.967, 0])
        #expect(bounded.map(\.end) == [35, 0.4])
    }

    @Test("AssemblyAI channel labels become Amanu sides")
    func channelLabelsBecomeSides() {
        let mapped = MultichannelSpeakerLabels.map([
            TranscriptSegment(start: 0, end: 1, text: "local", speaker: "1A"),
            TranscriptSegment(start: 1, end: 2, text: "remote one", speaker: "2A"),
            TranscriptSegment(start: 2, end: 3, text: "remote two", speaker: "2B"),
            TranscriptSegment(start: 3, end: 4, text: "unknown"),
        ])

        #expect(mapped.map(\.speaker) == ["me A", "them A", "them B", "speaker"])
    }

    @Test("A side left with one voice after echo filtering loses its suffix")
    func singleVoiceSidesBecomePlain() {
        let collapsed = MultichannelSpeakerLabels.collapseSingleSides([
            .init(speaker: "them A", start_ms: 0, end_ms: 1000, text: "remote"),
            .init(speaker: "me B", start_ms: 1000, end_ms: 2000, text: "local"),
        ])
        #expect(collapsed.map(\.speaker) == ["them", "me"])
    }

    @Test("Multiple microphone voices collapse to plain me while remote voices stay distinct")
    func multipleMicVoicesCollapseToPlainMe() {
        let collapsed = MultichannelSpeakerLabels.collapseSingleSides([
            .init(speaker: "me A", start_ms: 0, end_ms: 1000, text: "first"),
            .init(speaker: "me B", start_ms: 1200, end_ms: 2000, text: "second"),
            .init(speaker: "them A", start_ms: 2100, end_ms: 3000, text: "remote one"),
            .init(speaker: "them B", start_ms: 3100, end_ms: 4000, text: "remote two"),
        ])
        #expect(collapsed.map(\.speaker) == ["me", "me", "them A", "them B"])
    }

    @Test("A silent mic track sends mono system audio to multichannel engines and keeps remote voices",
          .freshHome(config: #"{"offline_echo_cancellation": false}"#))
    func silentMicSendsMonoSystemToMultichannelEngine() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-12-14-silent-mic")
        let mic = dir.appendingPathComponent("mic.caf")
        try FileManager.default.removeItem(at: mic)
        try TestAudio.write(to: mic, seconds: 3) { _, _ in 0 }

        let observedChannels = OSAllocatedUnfairLock<[AVAudioChannelCount]>(initialState: [])
        let engine = FakeEngine("assemblyai", input: .multichannel, answer: { audio, _ in
            let channels = try AVAudioFile(forReading: audio).processingFormat.channelCount
            observedChannels.withLock { $0.append(channels) }
            return [
                TranscriptSegment(start: 0.2, end: 1.0, text: "Привет", speaker: "A"),
                TranscriptSegment(start: 1.2, end: 2.0, text: "Как дела?", speaker: "B"),
            ]
        })

        try await TranscriptionCoordinator(engine: engine, onStop: { nil }).transcribeNow(dir)

        #expect(observedChannels.withLock { $0 } == [1])
        let transcript = try #require(PostProcessor.readTranscript(dir))
        #expect(transcript.segments.map(\.speaker) == ["them A", "them B"])
    }

    @Test("A silent mic channel inside a compressed stereo archive also sends mono system audio",
          .freshHome(config: #"{"offline_echo_cancellation": false, "keep_audio": true}"#))
    func silentArchivedMicChannelSendsMonoSystem() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-12-14-silent-archive")
        let mic = dir.appendingPathComponent("mic.caf")
        try FileManager.default.removeItem(at: mic)
        try TestAudio.write(to: mic, seconds: 2) { _, _ in 0 }
        TrackCompressor.compress(sessionDir: dir)

        let observedChannels = OSAllocatedUnfairLock<[AVAudioChannelCount]>(initialState: [])
        let engine = FakeEngine("assemblyai", input: .multichannel, answer: { audio, _ in
            let channels = try AVAudioFile(forReading: audio).processingFormat.channelCount
            observedChannels.withLock { $0.append(channels) }
            return [TranscriptSegment(start: 0.2, end: 1.0, text: "Только собеседник", speaker: "A")]
        })

        try await TranscriptionCoordinator(engine: engine, onStop: { nil }).transcribeNow(dir)

        #expect(observedChannels.withLock { $0 } == [1])
        let transcript = try #require(PostProcessor.readTranscript(dir))
        #expect(transcript.segments.map(\.speaker) == ["them"])
        #expect(!FileManager.default.fileExists(
            atPath: dir.appendingPathComponent(TranscriptionInputs.soloSystemFile).path))
    }

    @Test("Hallucinated mic segments emitted during muted stretches are dropped while real speech stays",
          .freshHome(config: #"{"offline_echo_cancellation": false}"#))
    func silentStretchMicHallucinationsAreDropped() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-12-14-muted-stretch")
        let mic = dir.appendingPathComponent("mic.caf")
        try FileManager.default.removeItem(at: mic)
        // Real speech for 0..1s, muted silence for 1..4s.
        try TestAudio.write(to: mic, seconds: 4) { _, frame in
            let t = Double(frame) / 48_000
            return t < 1.0 ? Float(0.1 * sin(2 * .pi * 440 * t)) : 0
        }
        let system = dir.appendingPathComponent("system.caf")
        try FileManager.default.removeItem(at: system)
        try TestAudio.writeTone(to: system, seconds: 4, frequency: 330, amplitude: 0.1)

        let engine = FakeEngine("assemblyai", input: .multichannel, answer: { _, _ in
            [
                TranscriptSegment(start: 0.1, end: 0.9, text: "Привет, я тут", speaker: "1A"),
                TranscriptSegment(start: 2.0, end: 2.8, text: "Продолжение следует...", speaker: "1A"),
                TranscriptSegment(start: 2.9, end: 3.7, text: "Редактор субтитров А.Семкин", speaker: "1B"),
                TranscriptSegment(start: 1.5, end: 2.5, text: "Обсуждаем релиз", speaker: "2A"),
                TranscriptSegment(start: 3.0, end: 3.8, text: "Согласен", speaker: "2B"),
            ]
        })

        try await TranscriptionCoordinator(engine: engine, onStop: { nil }).transcribeNow(dir)

        let transcript = try #require(PostProcessor.readTranscript(dir))
        #expect(transcript.segments.map(\.speaker) == ["me", "them A", "them B"])
        #expect(transcript.segments.map(\.text) == ["Привет, я тут", "Обсуждаем релиз", "Согласен"])
    }

    @Test("When both tracks are digital silence, multichannel engines are not called",
          .freshHome(config: #"{"offline_echo_cancellation": false}"#))
    func bothTracksSilentSkipsMultichannelUpload() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-12-14-all-silent")
        for name in ["mic.caf", "system.caf"] {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.removeItem(at: url)
            try TestAudio.write(to: url, seconds: 2) { _, _ in 0 }
        }

        let engine = FakeEngine("assemblyai", input: .multichannel, answer: { _, _ in
            [TranscriptSegment(start: 0.1, end: 1.0, text: "phantom", speaker: "1A")]
        })

        do {
            try await TranscriptionCoordinator(engine: engine, onStop: { nil }).transcribeNow(dir)
            Issue.record("Expected permanent empty-transcript failure when both tracks are silent")
        } catch {
            #expect((error as? TranscriptionFailure)?.isPermanent == true)
        }
        #expect(engine.counts.heard.isEmpty)
    }

    @Test("A transcription request keeps channel separation and diarization")
    func requestEnablesMultichannelSpeakerLabels() throws {
        let body = AssemblyAIEngine.requestBody(
            audioURL: "https://example.test/audio.m4a",
            expectedLanguages: ["ru", "en"],
            speechModel: "universal-3-pro")

        #expect(body["audio_url"] as? String == "https://example.test/audio.m4a")
        #expect(body["multichannel"] as? Bool == true)
        #expect(body["speaker_labels"] as? Bool == true)
        #expect(body["speech_model"] as? String == "universal-3-pro")
        let detection = try #require(body["language_detection_options"] as? [String: Any])
        #expect(detection["code_switching"] as? Bool == true)
        #expect(detection["expected_languages"] as? [String] == ["ru", "en"])
        #expect(detection["fallback_language"] as? String == "ru")
    }

    @Test("Automatic detection enables code switching on mono and multichannel audio", arguments: [false, true])
    func automaticRequestEnablesCodeSwitching(multichannel: Bool) throws {
        let body = AssemblyAIEngine.requestBody(
            audioURL: "https://example.test/audio.m4a", expectedLanguages: [],
            speechModel: nil, multichannel: multichannel)
        #expect(body["language_detection"] as? Bool == true)
        #expect(body["language_code"] == nil)
        #expect(body["multichannel"] as? Bool == (multichannel ? true : nil))
        let detection = try #require(body["language_detection_options"] as? [String: Any])
        #expect(detection["code_switching"] as? Bool == true)
        #expect(detection["expected_languages"] == nil)
    }

    @Test("Multichannel responses never reuse a cache made from a mono mix")
    func multichannelCacheHasItsOwnName() async throws {
        let folder = URL(fileURLWithPath: "/tmp/meeting")
        let audio = folder.appendingPathComponent("multichannel.m4a")
        let engine = try AssemblyAIEngine(apiKey: "test-key")
        let cache = await engine.cacheURL(for: audio, multichannel: true)
        // What a session transcribed from a mono mix, before multichannel,
        // left behind — and what must never be read back as this one's answer.
        let legacy = folder.appendingPathComponent("transcript.assemblyai.json")
        #expect(cache.path != legacy.path)
        #expect(cache != (await engine.cacheURL(for: audio, multichannel: false)))
        let beforeCodeSwitching = ProviderCache.url(in: folder, provider: .assemblyAI,
            parts: [audio.lastPathComponent, "universal", "", "multichannel"])
        #expect(cache != beforeCodeSwitching)
        // Beside the audio it was made from, so it goes wherever the session goes.
        #expect(cache.deletingLastPathComponent().path == folder.path)
    }

    /// The server's verdict on a silent recording, verbatim from the call that
    /// found this: a nineteen-second join with nobody speaking.
    @Test("A server-side verdict of no speech is permanent")
    func noSpokenAudioIsPermanent() {
        let error = AssemblyAIEngine.EngineError.transcriptFailed(
            "language_detection cannot be performed on files with no spoken audio.")
        #expect(error.isPermanent)
    }

    @Test("Our own empty result is permanent too")
    func emptyIsPermanent() {
        #expect(AssemblyAIEngine.EngineError.empty.isPermanent)
    }

    /// Everything else that comes back on a failed transcript happened to the
    /// request rather than to the audio, and the audio deserves another go.
    @Test("Other failures are still worth retrying")
    func everythingElseIsTemporary() {
        #expect(!AssemblyAIEngine.EngineError.transcriptFailed(
            "Transcoding failed. Please try again.").isPermanent)
        #expect(!CloudHTTP.Failure.unavailable(
            service: "assemblyai", what: "upload", status: 500, body: "").isPermanent)
        #expect(!AssemblyAIEngine.EngineError.timedOut.isPermanent)
        #expect(!AssemblyAIEngine.EngineError.noAPIKey.isPermanent)
    }
}
