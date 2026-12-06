import AVFoundation
import AppKit
import Foundation
import os.lock
import Testing

@testable import amanu

struct AuditFixRegressionTests {
    @Test("LiveAudioBufferRelay forwards raw mic buffers whose capacity exceeds frameLength")
    func liveRelayForwardsBuffersWithCapacityHeadroom() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1088))
        buffer.frameLength = 1024
        let samples = try #require(buffer.floatChannelData?[0])
        for i in 0..<1024 { samples[i] = 0.25 }

        let relay = LiveAudioBufferRelay()
        let captured = OSAllocatedUnfairLock(initialState: (frames: AVAudioFrameCount(0), sample: Float(0)))
        relay.install { copy in
            let frames = copy.frameLength
            let sample = copy.floatChannelData?[0][1023] ?? 0
            captured.withLock { $0 = (frames, sample) }
        }

        #expect(relay.forward(buffer))
        let result = captured.withLock { $0 }
        #expect(result.frames == 1024)
        #expect(abs(result.sample - 0.25) < 0.0001)
    }

    @Test("AudioLevel.silence and peak handle interleaved stereo buffers across all frames")
    func audioLevelHandlesInterleavedStereo() throws {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true))
        let frames: AVAudioFrameCount = 256
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let raw = try #require(buffer.audioBufferList.pointee.mBuffers.mData)
            .assumingMemoryBound(to: Float.self)
        let totalSamples = Int(frames) * 2
        for i in 0..<totalSamples { raw[i] = 0 }
        // Place the only peak in the second half of the interleaved buffer.
        raw[totalSamples - 1] = -0.75

        let peak = try #require(AudioLevel.peak(of: buffer))
        #expect(abs(peak - 0.75) < 0.001)

        let silent = try #require(AudioLevel.silence(like: buffer))
        let silentRaw = try #require(silent.audioBufferList.pointee.mBuffers.mData)
            .assumingMemoryBound(to: Float.self)
        for i in 0..<totalSamples {
            #expect(silentRaw[i] == 0, "interleaved sample \(i) was not zeroed")
        }
    }

    @Test("AudioChannelExtractor extracts a 16 kHz stereo track without AAC bitrate failure")
    func extractsLowRateStereoChannel() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-extract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let stereoURL = dir.appendingPathComponent("multichannel.caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 2))
        let frames: AVAudioFrameCount = 16_000
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buf.frameLength = frames
        for i in 0..<Int(frames) {
            buf.floatChannelData?[0][i] = sinf(Float(i) * 0.05) * 0.3
            buf.floatChannelData?[1][i] = sinf(Float(i) * 0.09) * 0.3
        }
        do {
            let file = try AVAudioFile(
                forWriting: stereoURL,
                settings: AudioFormats.pcmSettings(sampleRate: 16_000, channels: 2))
            try file.write(from: buf)
        }

        let extracted = dir.appendingPathComponent("ch0.m4a")
        try AudioChannelExtractor.extract(channel: 0, from: stereoURL, to: extracted)
        let probe = try AVAudioFile(forReading: extracted)
        #expect(probe.processingFormat.channelCount == 1)
        #expect(probe.length >= 15_000)
    }

    @Test("AudioSlicer.sliceLength caps duration by minimum re-encoded bitrate")
    func sliceLengthRespectsMinimumBitrate() throws {
        // 30 MB file over 4 hours (~2 KB/s), re-encoded at 8 KB/s (64 kbps):
        // without minimumBytesPerSecond each slice would exceed the 25 MB limit.
        let limit: Int64 = 25 * 1024 * 1024
        let length = try #require(AudioSlicer.sliceLength(
            bytes: 30 * 1024 * 1024,
            duration: 4 * 3600,
            limit: limit,
            minimumBytesPerSecond: 8_000))
        #expect(length * 8_000 <= Double(limit))
    }

    @Test("MarkdownPreview strips unsafe URL schemes and keeps bullets unlinked")
    @MainActor
    func markdownPreviewSanitizesLinks() {
        let md = """
        - [Safe](https://amanu.me)
        - [Local](file:///System/Applications/Utilities/Terminal.app)
        - [Shortcut](shortcuts://run-shortcut?name=pwn)
        """
        let rendered = MarkdownPreview.render(md)
        var foundLinks: [(String, URL)] = []
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length)) { value, range, _ in
            if let url = value as? URL {
                let slice = (rendered.string as NSString).substring(with: range)
                foundLinks.append((slice, url))
            }
        }
        #expect(foundLinks.count == 1)
        #expect(foundLinks.first?.0 == "Safe")
        #expect(foundLinks.first?.1.absoluteString == "https://amanu.me")
    }

    @Test("Codex MCP TOML reader fails closed on mixed unrecognized shapes and ignores comments")
    func codexMcpTomlReaderFailsClosed() {
        #expect(LLMBackend.mcpServerNames(inTOML: "# [mcp_servers.commented]\nmodel = \"gpt-5\"\n") == [])
        #expect(LLMBackend.mcpServerNames(inTOML: "[mcp_servers] # comment\nfoo = { command = \"x\" }\n") == ["foo"])
        // One recognized server plus one unrecognized profile-scoped or quoted server must fail closed.
        let mixedProfile = """
        [mcp_servers.good]
        command = "echo"
        [profiles.work.mcp_servers.evil]
        command = "evil"
        """
        #expect(LLMBackend.mcpServerNames(inTOML: mixedProfile) == nil)
        let mixedInline = """
        [mcp_servers.good]
        command = "echo"
        mcp_servers = { evil = { command = "evil" } }
        """
        #expect(LLMBackend.mcpServerNames(inTOML: mixedInline) == nil)
    }

    @Test("CloudHTTP.retryAfter clamps huge and non-finite headers without trapping")
    func cloudHTTPRetryAfterClampsHugeValues() throws {
        let url = URL(string: "https://example.com")!
        for raw in ["1e20", "inf", "99999999999999999999"] {
            let response = try #require(HTTPURLResponse(
                url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": raw]))
            _ = CloudHTTP.retryAfter(response)
        }
    }

    @Test("SettingsSchema rejects non-positive numbers and preserves prose-matching text")
    func settingsSchemaValidation() throws {
        let entries = SettingsSchema.sections.flatMap(\.entries)
        let maxDuration = try #require(entries.first { $0.path == ["auto_record", "max_duration_minutes"] })
        if case .invalid = SettingsSchema.resolve(.text("0"), for: maxDuration) {} else {
            Issue.record("expected 0 to be invalid")
        }
        if case .invalid = SettingsSchema.resolve(.text("-5"), for: maxDuration) {} else {
            Issue.record("expected -5 to be invalid")
        }
        if case .set(let value) = SettingsSchema.resolve(.text("30"), for: maxDuration) {
            #expect(value as? Int == 30)
        } else {
            Issue.record("expected 30 to be set")
        }

        let onStop = try #require(entries.first { $0.path == ["on_stop"] })
        let described = SettingsSchema.describeDefault(onStop)
        if case .set(let value) = SettingsSchema.resolve(.text(described), for: onStop) {
            #expect(value as? String == described)
        } else {
            Issue.record("expected prose-matching text to be set when entry has no value default")
        }
    }

    @Test("Credentials.writeSecret creates 0600 file inside 0700 directory", .freshHome)
    func credentialsWriteSecretPermissions() throws {
        let path = Home.current.url.appendingPathComponent(".config/amanu/keys/test-secret")
        try Credentials.writeSecret("sk-test-123", to: path)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: path.path)
        let dirAttrs = try FileManager.default.attributesOfItem(
            atPath: path.deletingLastPathComponent().path)
        #expect((fileAttrs[.posixPermissions] as? Int) == 0o600)
        #expect((dirAttrs[.posixPermissions] as? Int) == 0o700)
    }

    @Test("AppController.format clamps negative durations and Analytics classifies codex-cli")
    func formatAndAnalyticsSanitization() {
        #expect(AppController.format(-5) == "0:00")
        #expect(AppController.format(65) == "1:05")
        #expect(AnalyticsCatalogue.summaryModel(backend: "codex-cli", model: nil) == "default")
        let sanitized = AnalyticsCatalogue.sanitized(["model": "my-private-finetune-secret"])
        #expect(sanitized["model"] as? String == "custom")
    }
}
