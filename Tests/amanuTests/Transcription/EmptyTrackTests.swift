import AVFoundation
import Foundation
import Testing

@testable import amanu

/// A side that recorded nothing is a silent side, not a broken recording.
@Suite(.freshHome(config: #"{"offline_echo_cancellation": false}"#))
struct EmptyTrackTests {
    /// Refuses a file with no frames the way Whisper and GigaAM do: as
    /// unreadable audio, which is permanent.
    private static func strictLocalEngine() -> FakeEngine {
        FakeEngine("whisper", answer: { audio, call in
            let file = try AVAudioFile(forReading: audio)
            guard file.length > 0 else { throw WhisperEngine.EngineError.unreadableAudio(audio, nil) }
            return try FakeEngine.speech(audio, call)
        })
    }

    private static func emptyTrack(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
        _ = try AVAudioFile(
            forWriting: url, settings: AudioFormats.pcmSettings(sampleRate: 48_000, channels: 1))
    }

    @Test("A track created but never written is transcribed as silence")
    func headerOnlyTrackIsSilent() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-09-28-a")
        try Self.emptyTrack(dir.appendingPathComponent("system.caf"))
        let engine = Self.strictLocalEngine()

        try await TranscriptionCoordinator(engine: engine, onStop: { nil }).transcribeNow(dir)

        let transcript = try #require(PostProcessor.readTranscript(dir))
        #expect(transcript.segments.map(\.speaker) == ["me"])
        #expect(engine.counts.heard.map(\.lastPathComponent) == ["mic.caf"])
        #expect(!TranscriptionFailurePolicy.hasGivenUp(on: dir))
    }

    /// A system tap that delivered nothing but zeros for the whole meeting
    /// sent Whisper a line of "Thank you." every 30 seconds (#69).
    @Test("A track of digital silence is not sent to the engine")
    func digitallySilentTrackIsSkipped() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-09-28-a")
        let system = dir.appendingPathComponent("system.caf")
        try FileManager.default.removeItem(at: system)
        try TestAudio.write(to: system, seconds: 3) { _, _ in 0 }
        let engine = Self.strictLocalEngine()

        try await TranscriptionCoordinator(engine: engine, onStop: { nil }).transcribeNow(dir)

        #expect(PostProcessor.readTranscript(dir)?.segments.map(\.speaker) == ["me"])
        #expect(engine.counts.heard.map(\.lastPathComponent) == ["mic.caf"])
    }

    @Test("A quiet track that is not silence is still transcribed")
    func quietTrackIsTranscribed() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-09-28-a")
        let system = dir.appendingPathComponent("system.caf")
        try FileManager.default.removeItem(at: system)
        try TestAudio.writeTone(to: system, seconds: 3, frequency: 440, amplitude: 0.005)
        let engine = Self.strictLocalEngine()

        try await TranscriptionCoordinator(engine: engine, onStop: { nil }).transcribeNow(dir)

        #expect(engine.counts.heard.map(\.lastPathComponent).sorted() == ["mic.caf", "system.caf"])
    }

    @Test("A zero-byte track is silence too")
    func zeroByteTrackIsSilent() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-09-28-a")
        try Data().write(to: dir.appendingPathComponent("mic.caf"))

        try await TranscriptionCoordinator(engine: Self.strictLocalEngine(), onStop: { nil })
            .transcribeNow(dir)

        #expect(PostProcessor.readTranscript(dir)?.segments.map(\.speaker) == ["them"])
    }

    /// The microphone can fall back to raw capture and leave no mic.caf at
    /// all. The per-track path threw for it, so a local engine counted the
    /// session three times, retired it, and never transcribed the far end.
    @Test("A track that is not on disk is a silent side, not a failure")
    func missingTrackIsSilent() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-09-28-a")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("mic.caf"))
        let engine = Self.strictLocalEngine()

        try await TranscriptionCoordinator(engine: engine, onStop: { nil }).transcribeNow(dir)

        #expect(PostProcessor.readTranscript(dir)?.segments.map(\.speaker) == ["them"])
        #expect(engine.counts.heard.map(\.lastPathComponent) == ["system.caf"])
        #expect(SessionState.value(dir, SessionState.Key.transcriptionAttempts) == nil)
    }

    @Test("With every track gone there is no recording, and that is still an error")
    func everyTrackMissingIsAnError() async throws {
        let recordings = try TestRecordings()
        defer { recordings.remove() }
        let dir = try recordings.session("2026-09-28-a")
        try FileManager.default.removeItem(at: dir.appendingPathComponent("mic.caf"))
        try Self.emptyTrack(dir.appendingPathComponent("system.caf"))
        let engine = Self.strictLocalEngine()

        await #expect(throws: CocoaError.self) {
            try await TranscriptionCoordinator(engine: engine, onStop: { nil }).transcribeNow(dir)
        }
        #expect(engine.counts.heard.isEmpty)
    }

    @Test("Unreadable audio is permanent in every local engine")
    func unreadableIsPermanentEverywhere() {
        let url = URL(fileURLWithPath: "/tmp/broken.caf")
        #expect(ParakeetEngine.EngineError.unreadableAudio(url, nil).isPermanent)
        #expect(WhisperEngine.EngineError.unreadableAudio(url, nil).isPermanent)
        #expect(GigaAMEngine.EngineError.unreadableAudio(url, nil).isPermanent)
        #expect(!ParakeetEngine.EngineError.notPrepared.isPermanent)
    }
}
