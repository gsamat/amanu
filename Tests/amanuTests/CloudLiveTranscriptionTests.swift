@preconcurrency import AVFoundation
import Foundation
import os.lock
import Testing

@testable import amanu

struct CloudLiveTranscriptionTests {
    // MARK: - Config & credentials

    @Test("Cloud live transcription defaults match the latest 2026 models", .freshHome)
    func configDefaults() {
        #expect(Config.liveTranscriptionProvider() == .local)
        #expect(Config.liveTranscriptionGeminiModel() == "gemini-transcribe-live-1")
        #expect(Config.liveTranscriptionOpenAIModel() == "gpt-live-transcribe")
        #expect(Config.liveTranscriptionDeepgramModel() == "nova-3")
        #expect(LiveTranscriptionLanguage.isoCode(for: "ru-RU") == "ru")
        #expect(LiveTranscriptionLanguage.isoCode(for: "en") == "en")
        #expect(LiveTranscriptionLanguage.isoCode(for: "nb-NO") == "no")
        #expect(LiveTranscriptionLanguage.isoCode(for: "auto") == nil)
        #expect(LiveTranscriptionLanguage.isoCode(for: nil) == nil)
    }

    @Test("Legacy or local live configs never silently fall back to cloud on Intel Macs")
    func intelPrivacyGuard() {
        let legacy: [String: Any] = ["live_transcription": ["enabled": true]]
        let explicitLocal: [String: Any] = ["live_transcription": ["enabled": true, "provider": "local"]]
        let explicitCloud: [String: Any] = ["live_transcription": ["enabled": true, "provider": "gemini"]]

        #expect(Config.liveTranscriptionProvider(in: legacy) == .local)
        #expect(!Config.liveTranscriptionEnabled(in: legacy, supportsLocalModels: false))
        #expect(!Config.liveTranscriptionEnabled(in: explicitLocal, supportsLocalModels: false))
        #expect(Config.liveTranscriptionEnabled(in: explicitCloud, supportsLocalModels: false))
        #expect(Config.liveTranscriptionEnabled(in: legacy, supportsLocalModels: true))
    }

    @Test("Gemini and Deepgram keys read env, configured path, and Amanu drawer; OpenAI reuses its shared key")
    func keyResolution() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amanu-live-keys-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let envHome = Home(
            url: dir,
            environment: [
                "GEMINI_API_KEY": "gem-env",
                "DEEPGRAM_API_KEY": "dg-env",
                "OPENAI_API_KEY": "oai-env",
            ],
            discoversTools: false,
            languageModels: { _ in [] }
        )
        Home.$scoped.withValue(envHome) {
            #expect(Config.geminiKey() == "gem-env")
            #expect(Config.deepgramKey() == "dg-env")
            #expect(LiveTranscriptionProvider.openai.apiKey() == "oai-env")
            #expect(Credentials.hasLiveKey(for: .gemini))
            #expect(Credentials.hasLiveKey(for: .deepgram))
            #expect(Credentials.hasLiveKey(for: .openai))
        }

        let fileHome = Home(
            url: dir, environment: [:], discoversTools: false, languageModels: { _ in [] }
        )
        try Home.$scoped.withValue(fileHome) {
            try Credentials.writeSecret("gem-file", to: Config.geminiKeyPath)
            try Credentials.writeSecret("dg-file", to: Config.deepgramKeyPath)
            #expect(Config.geminiKey() == "gem-file")
            #expect(Config.deepgramKey() == "dg-file")

            // Whitespace-only api_key_path falls back to Amanu's drawer consistently with Credentials.liveSlot.
            try Data(#"{"live_transcription":{"gemini":{"api_key_path":"   "},"deepgram":{"api_key_path":""}}}"#.utf8)
                .write(to: Config.path)
            #expect(Config.geminiKey() == "gem-file")
            #expect(Config.deepgramKey() == "dg-file")
        }

        // GOOGLE_API_KEY is a fallback behind Amanu's saved Gemini drawer key.
        let googleFallbackHome = Home(
            url: dir, environment: ["GOOGLE_API_KEY": "google-maps-key"],
            discoversTools: false, languageModels: { _ in [] }
        )
        Home.$scoped.withValue(googleFallbackHome) {
            #expect(Config.geminiKey() == "gem-file")
            #expect(!Credentials.liveKeyFromEnvironment(for: .gemini))
        }
    }

    @Test("Credentials probes handle Gemini invalid key vs region 400 and Deepgram 401 cleanly")
    func keyProbes() async {
        let geminiOK = StubHTTP { req, _ in
            #expect(req.header("x-goog-api-key") == "good-gem")
            return .json(200, #"{"models":[]}"#)
        }
        let geminiBad = StubHTTP { _, _ in
            .json(400, #"{"error":{"status":"INVALID_ARGUMENT","details":[{"reason":"API_KEY_INVALID"}]}}"#)
        }
        let geminiRegion = StubHTTP { _, _ in
            .json(400, #"{"error":{"status":"FAILED_PRECONDITION","message":"User location is not supported for the API use."}}"#)
        }
        let dgOK = StubHTTP { req, _ in
            #expect(req.header("authorization") == "Token good-dg")
            return .json(200, #"{"access_token_id":"abc"}"#)
        }
        let dgBad = StubHTTP { _, _ in .json(401, #"{"err_code":"INVALID_AUTH"}"#) }

        #expect(await Credentials.gemini("good-gem", session: geminiOK.session) == .works)
        #expect(await Credentials.gemini("bad-gem", session: geminiBad.session) == .refused)
        #expect(await Credentials.gemini("region-gem", session: geminiRegion.session) == .unexpected(status: 400))
        #expect(await Credentials.deepgram("good-dg", session: dgOK.session) == .works)
        #expect(await Credentials.deepgram("bad-dg", session: dgBad.session) == .refused)
    }

    @Test("Empty final retracts provisional noise and SetupProgress reports missing cloud live key")
    func retractProvisionalAndSetupProgress() {
        var state = LiveTranscriptState()
        let epoch = state.beginRecording(enabled: true)
        state.applyPartial(speaker: .you, text: "uh", startMilliseconds: 100, epoch: epoch)
        state.applyPartial(speaker: .them, text: "Hello", startMilliseconds: 200, epoch: epoch)
        let retracted = state.retractProvisional(speaker: .you, epoch: epoch)
        #expect(retracted)
        #expect(state.entries == [
            .speech(.init(speaker: .them, text: "Hello", startMilliseconds: 200, isProvisional: true))
        ])

        let progress = SetupProgress(.init(liveKeyMissing: true))
        #expect(progress.outstanding == [.liveKey])
    }

    @Test("SettingsApplier rewires live transcription when the provider or model changes while enabled")
    @MainActor
    func applierDetectsProviderSwitch() {
        let before = SettingsApplier.Snapshot(
            liveTranscription: true,
            liveTranscriptionProvider: "gemini",
            liveTranscriptionModel: "gemini-transcribe-live-1",
            menuBarIcon: true,
            dockIcon: true,
            recordingsRoot: URL(fileURLWithPath: "/tmp/Recordings"))
        var after = before
        after.liveTranscriptionProvider = "openai"
        after.liveTranscriptionModel = "gpt-live-transcribe"
        #expect(SettingsApplier.changes(from: before, to: after) == [.liveTranscription(true)])
    }

    // MARK: - Protocol codecs

    @Test("GeminiLiveCodec encodes setup/audio with header auth and parses interim and final events")
    func geminiCodec() throws {
        var codec = GeminiLiveCodec()
        let req = try codec.makeRequest(apiKey: "secret-gem", model: "gemini-transcribe-live-1", language: "ru-RU")
        #expect(req.url?.absoluteString.contains("BidiGenerateContent") == true)
        #expect(req.url?.query == nil)
        #expect(req.value(forHTTPHeaderField: "x-goog-api-key") == "secret-gem")

        let setup = try #require(codec.setupMessage(model: "gemini-transcribe-live-1", language: "ru-RU"))
        if case .string(let text) = setup {
            #expect(text.contains("models/gemini-transcribe-live-1"))
            #expect(text.contains("inputAudioTranscription"))
            #expect(text.contains("\"languageCodes\":[\"ru\"]"))
        } else {
            Issue.record("Expected JSON setup message")
        }

        let ack = try codec.parse(Data(#"{"setupComplete":{}}"#.utf8))
        #expect(ack.isSetupComplete)

        let goAway = try codec.parse(Data(#"{"goAway":{"timeLeft":"30s"}}"#.utf8))
        #expect(goAway.needsReconnect)

        let interim = try codec.parse(Data(#"{"serverContent":{"interimInputTranscription":{"text":"Привет"}}}"#.utf8))
        #expect(interim.events == [.partial("Привет")])

        let final = try codec.parse(Data(#"{"serverContent":{"inputTranscription":{"text":"Привет, мир."}}}"#.utf8))
        #expect(final.events == [.final("Привет, мир.")])

        #expect(throws: CloudLiveError.server("API key not valid")) {
            _ = try codec.parse(Data(#"{"error":{"message":"API key not valid"}}"#.utf8))
        }
    }

    @Test("OpenAILiveCodec configures 24kHz PCM with null turn detection and accumulates deltas")
    func openAICodec() throws {
        var codec = OpenAILiveCodec()
        let req = try codec.makeRequest(apiKey: "secret-oai", model: "gpt-live-transcribe", language: "ru-RU")
        #expect(req.url?.absoluteString == "wss://api.openai.com/v1/realtime?intent=transcription")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer secret-oai")

        let setup = try #require(codec.setupMessage(model: "gpt-live-transcribe", language: "ru-RU"))
        if case .string(let text) = setup {
            #expect(text.contains("gpt-live-transcribe"))
            #expect(text.contains("24000"))
            #expect(text.contains("\"language\":\"ru\""))
            #expect(text.contains("\"turn_detection\":null"))
        } else {
            Issue.record("Expected JSON session.update")
        }

        let ack = try codec.parse(Data(#"{"type":"session.updated"}"#.utf8))
        #expect(ack.isSetupComplete)

        let d1 = try codec.parse(Data(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_1","delta":" Hello"}"#.utf8))
        let d2 = try codec.parse(Data(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_1","delta":" world"}"#.utf8))
        let done = try codec.parse(Data(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_1","transcript":"Hello world."}"#.utf8))
        #expect(d1.events == [.partial("Hello")])
        #expect(d2.events == [.partial("Hello world")])
        #expect(done.events == [.final("Hello world.")])

        // Overlapping item switch closes previous item and ignores stale completion; per-item failure is non-fatal.
        let i2 = try codec.parse(Data(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_2","delta":"First"}"#.utf8))
        let i3 = try codec.parse(Data(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_3","delta":"Second"}"#.utf8))
        let staleDone = try codec.parse(Data(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_2","transcript":"First."}"#.utf8))
        let itemFail = try codec.parse(Data(#"{"type":"conversation.item.input_audio_transcription.failed","item_id":"item_3"}"#.utf8))
        #expect(i2.events == [.partial("First")])
        #expect(i3.events == [.segmentEnded, .partial("Second")])
        #expect(staleDone.events.isEmpty)
        #expect(itemFail.events == [.segmentEnded])

        #expect(throws: CloudLiveError.server("bad rate")) {
            _ = try codec.parse(Data(#"{"type":"error","error":{"message":"bad rate"}}"#.utf8))
        }
    }

    @Test("DeepgramLiveCodec supports both nova-3 (/v1/listen) and flux (/v2/listen)")
    func deepgramCodec() throws {
        var nova = DeepgramLiveCodec(isFlux: false)
        let novaReq = try nova.makeRequest(apiKey: "secret-dg", model: "nova-3", language: "auto")
        #expect(novaReq.url?.path == "/v1/listen")
        #expect(novaReq.url?.query?.contains("model=nova-3") == true)
        #expect(novaReq.url?.query?.contains("language=multi") == true)
        #expect(novaReq.url?.query?.contains("utterance_end_ms=1000") == true)
        #expect(novaReq.value(forHTTPHeaderField: "Authorization") == "Token secret-dg")

        let r1 = try nova.parse(Data(#"{"type":"Results","is_final":false,"speech_final":false,"channel":{"alternatives":[{"transcript":"Hello"}]}}"#.utf8))
        let r2 = try nova.parse(Data(#"{"type":"Results","is_final":true,"speech_final":false,"channel":{"alternatives":[{"transcript":"Hello,"}]}}"#.utf8))
        let r3 = try nova.parse(Data(#"{"type":"Results","is_final":false,"speech_final":false,"channel":{"alternatives":[{"transcript":"world"}]}}"#.utf8))
        let r4 = try nova.parse(Data(#"{"type":"Results","is_final":true,"speech_final":true,"channel":{"alternatives":[{"transcript":"world."}]}}"#.utf8))
        let r5 = try nova.parse(Data(#"{"type":"Results","is_final":false,"speech_final":true,"channel":{"alternatives":[{"transcript":"Quick."}]}}"#.utf8))
        #expect(r1.events == [.partial("Hello")])
        #expect(r2.events == [.partial("Hello,")])
        #expect(r3.events == [.partial("Hello, world")])
        #expect(r4.events == [.final("Hello, world.")])
        #expect(r5.events == [.final("Quick.")])

        var flux = DeepgramLiveCodec(isFlux: true)
        let fluxReq = try flux.makeRequest(apiKey: "secret-dg", model: "flux-general-multi", language: "ru")
        #expect(fluxReq.url?.path == "/v2/listen")
        #expect(fluxReq.url?.query?.contains("model=flux-general-multi") == true)
        #expect(fluxReq.url?.query?.contains("language_hint=ru") == true)
        let f1 = try flux.parse(Data(#"{"type":"TurnInfo","event":"Update","transcript":"Привет"}"#.utf8))
        let f2 = try flux.parse(Data(#"{"type":"TurnInfo","event":"EndOfTurn","transcript":"Привет всем."}"#.utf8))
        #expect(f1.events == [.partial("Привет")])
        #expect(f2.events == [.final("Привет всем.")])
    }

    @Test("LivePCMConverter resamples 48kHz stereo Float32 audio into 16kHz and 24kHz mono Int16 PCM")
    func pcmResampling() throws {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false
        ))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = 4_800 // 100ms
        for i in 0..<4_800 {
            let sample = Float(sin(2 * Double.pi * 440 * Double(i) / 48_000)) * 0.5
            // Put signal ONLY on the right channel (left silent) to verify stereo downmix.
            buffer.floatChannelData?[0][i] = 0
            buffer.floatChannelData?[1][i] = sample
        }

        let conv16 = LivePCMConverter(sampleRate: 16_000)
        let conv24 = LivePCMConverter(sampleRate: 24_000)
        let first16 = try #require(conv16.convert(buffer))
        let second16 = try #require(conv16.convert(buffer))
        let first24 = try #require(conv24.convert(buffer))
        let second24 = try #require(conv24.convert(buffer))
        // First buffer incurs AVAudioConverter's polyphase filter priming; steady-state
        // 100ms chunks emit ~3200 bytes @ 16kHz Int16 and ~4800 bytes @ 24kHz Int16.
        #expect(first16.count > 2_000)
        #expect(abs(second16.count - 3_200) <= 64)
        #expect(first24.count > 3_000)
        #expect(abs(second24.count - 4_800) <= 64)
        // Right-only stereo input must produce non-zero PCM energy after downmixing.
        let peak16 = second16.withUnsafeBytes { raw -> Int16 in
            raw.bindMemory(to: Int16.self).reduce(0) { max($0, $1 == .min ? .max : abs($1)) }
        }
        #expect(peak16 > 1_000)
    }

    // MARK: - Coordinator offline dual-stream tests with mock WebSocket

    private final class MockLiveWebSocket: LiveWebSocket, @unchecked Sendable {
        let request: URLRequest
        private let lock = NSLock()
        private var sent: [URLSessionWebSocketTask.Message] = []
        private var queue: [URLSessionWebSocketTask.Message] = []
        private var waiters: [CheckedContinuation<URLSessionWebSocketTask.Message, Error>] = []
        private var closed = false

        init(request: URLRequest, initialResponses: [String] = []) {
            self.request = request
            self.queue = initialResponses.map { .string($0) }
        }

        var sentMessages: [URLSessionWebSocketTask.Message] { lock.withLock { sent } }
        var isClosed: Bool { lock.withLock { closed } }

        func push(_ json: String) {
            let msg: URLSessionWebSocketTask.Message = .string(json)
            let waiter: CheckedContinuation<URLSessionWebSocketTask.Message, Error>? = lock.withLock {
                if !waiters.isEmpty { return waiters.removeFirst() }
                queue.append(msg)
                return nil
            }
            waiter?.resume(returning: msg)
        }

        func send(_ message: URLSessionWebSocketTask.Message) async throws {
            lock.withLock { sent.append(message) }
        }

        func receive() async throws -> URLSessionWebSocketTask.Message {
            try await withCheckedThrowingContinuation { cont in
                enum Action { case deliver(URLSessionWebSocketTask.Message), fail, wait }
                let action: Action = lock.withLock {
                    if !queue.isEmpty { return .deliver(queue.removeFirst()) }
                    if closed { return .fail }
                    waiters.append(cont)
                    return .wait
                }
                switch action {
                case .deliver(let msg): cont.resume(returning: msg)
                case .fail: cont.resume(throwing: CloudLiveError.connectionClosed)
                case .wait: break
                }
            }
        }

        func close() {
            let pending: [CheckedContinuation<URLSessionWebSocketTask.Message, Error>] = lock.withLock {
                closed = true
                let list = waiters
                waiters.removeAll()
                return list
            }
            for w in pending { w.resume(throwing: CloudLiveError.connectionClosed) }
        }
    }

    @Test("Cloud live coordinator runs dual streams end to end and handles missing keys safely")
    func coordinatorCloudFlow() async throws {
        let sockets = OSAllocatedUnfairLock(initialState: [MockLiveWebSocket]())
        let coordinator = LiveTranscriptionCoordinator(
            webSocketFactory: { request in
                let ws = MockLiveWebSocket(request: request, initialResponses: [#"{"setupComplete":{}}"#])
                sockets.withLock { $0.append(ws) }
                return ws
            })

        // Missing API key fails safely without attaching sinks.
        let missingAttached = OSAllocatedUnfairLock(initialState: false)
        await coordinator.beginRecording(
            enabled: true,
            language: "ru-RU",
            provider: .gemini,
            model: "gemini-transcribe-live-1",
            apiKey: "",
            update: { _ in },
            attach: { sinks in missingAttached.withLock { $0 = $0 || sinks != nil } })
        let missingSnapshot = await coordinator.snapshot
        #expect(!missingAttached.withLock { $0 })
        if case .error = missingSnapshot.status {} else {
            Issue.record("Expected error status for missing key, got \(missingSnapshot.status)")
        }

        // Valid key connects both streams, attaches sinks, applies partials and finals.
        let updates = OSAllocatedUnfairLock<LiveTranscriptionCoordinator.Snapshot?>(initialState: nil)
        let attached = OSAllocatedUnfairLock<LiveTranscriptionCoordinator.SessionSinks?>(initialState: nil)
        await coordinator.beginRecording(
            enabled: true,
            language: "ru-RU",
            provider: .gemini,
            model: "gemini-transcribe-live-1",
            apiKey: "test-key",
            update: { s in updates.withLock { $0 = s } },
            attach: { sinks in attached.withLock { $0 = sinks } })

        for _ in 0..<100 where attached.withLock({ $0 }) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        let sinks = try #require(attached.withLock { $0 })
        let opened = sockets.withLock { $0 }
        #expect(opened.count == 2)

        // Feed one buffer into mic and simulate interim + final from both sides.
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600))
        buf.frameLength = 1_600
        sinks.mic(buf)
        sinks.system(buf)

        opened[0].push(#"{"serverContent":{"interimInputTranscription":{"text":"Привет"}}}"#)
        opened[0].push(#"{"serverContent":{"inputTranscription":{"text":"Привет от меня."}}}"#)
        opened[1].push(#"{"serverContent":{"inputTranscription":{"text":"Привет от собеседника."}}}"#)

        for _ in 0..<100 {
            let entries = updates.withLock { $0?.entries ?? [] }
            if entries.count == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let snap = try #require(updates.withLock { $0 })
        #expect(snap.status == .live)
        #expect(snap.provider == .gemini)
        let blocks = snap.entries.compactMap { entry -> LiveTranscriptState.Block? in
            if case .speech(let b) = entry { return b }
            return nil
        }
        #expect(blocks.count == 2)
        #expect(blocks.allSatisfy { !$0.isProvisional })
        #expect(Set(blocks.map(\.speaker)) == [.you, .them])

        await coordinator.finishRecording()
        #expect(opened.allSatisfy { $0.isClosed })
    }

    @Test("Stopping during a stalled handshake unblocks immediately and model switches advance epoch")
    func stopDuringStalledHandshakeAndModelSwitch() async throws {
        // 1. Stalled handshake (no setupComplete ever arrives) must unblock finishRecording promptly.
        let stalledSockets = OSAllocatedUnfairLock(initialState: [MockLiveWebSocket]())
        let stalledCoordinator = LiveTranscriptionCoordinator(
            webSocketFactory: { request in
                let ws = MockLiveWebSocket(request: request) // no initialResponses
                stalledSockets.withLock { $0.append(ws) }
                return ws
            })
        await stalledCoordinator.beginRecording(
            enabled: true,
            language: "en",
            provider: .gemini,
            model: "gemini-transcribe-live-1",
            apiKey: "test-key",
            update: { _ in },
            attach: { _ in })
        for _ in 0..<50 where stalledSockets.withLock({ $0.count }) < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let beforeStop = Date()
        await stalledCoordinator.finishRecording()
        #expect(Date().timeIntervalSince(beforeStop) < 2.0)
        #expect(stalledSockets.withLock { $0 }.allSatisfy { $0.isClosed })

        // 2. Switching Deepgram model mid-recording advances epoch so old socket errors cannot fail new stream.
        let switchSockets = OSAllocatedUnfairLock(initialState: [MockLiveWebSocket]())
        let switchCoordinator = LiveTranscriptionCoordinator(
            webSocketFactory: { request in
                let initial = request.url?.path == "/v2/listen" ? [#"{"type":"Connected"}"#] : []
                let ws = MockLiveWebSocket(request: request, initialResponses: initial)
                switchSockets.withLock { $0.append(ws) }
                return ws
            })
        await switchCoordinator.beginRecording(
            enabled: true, language: "en", provider: .deepgram, model: "nova-3",
            apiKey: "test-key", update: { _ in }, attach: { _ in })
        for _ in 0..<50 where switchSockets.withLock({ $0.count }) < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        await switchCoordinator.setEnabled(
            true, language: "en", provider: .deepgram, model: "flux-general-multi", apiKey: "test-key")
        for _ in 0..<50 where switchSockets.withLock({ $0.count }) < 4 {
            try await Task.sleep(for: .milliseconds(10))
        }
        let all = switchSockets.withLock { $0 }
        #expect(all.count == 4)
        #expect(all[0].isClosed && all[1].isClosed)
        let afterSwitch = await switchCoordinator.snapshot
        #expect(afterSwitch.status == .live)
        await switchCoordinator.finishRecording()
    }

    // MARK: - Live Keychain integration tests (opt-in via AMANU_RUN_CLOUD_LIVE_TESTS=1)

    @Test(
        "Real live WebSocket transcription works end to end for Gemini, OpenAI, and Deepgram",
        .enabled(if: ProcessInfo.processInfo.environment["AMANU_RUN_CLOUD_LIVE_TESTS"] == "1"))
    func realCloudProvidersIntegration() async throws {
        let env = ProcessInfo.processInfo.environment
        let geminiKey = try #require(env["GEMINI_API_KEY"] ?? env["GEMINI_PRIMARY_API_KEY"])
        let openAIKey = try #require(env["OPENAI_API_KEY"] ?? env["OPENAI_PRIMARY_API_KEY"])
        let deepgramKey = try #require(env["DEEPGRAM_API_KEY"] ?? env["DEEPGRAM_PRIMARY_API_KEY"])
        let audioPath = try #require(env["AMANU_LIVE_TEST_AUDIO"])

        // 1. Verify live key checks against real REST endpoints.
        #expect(await Credentials.gemini(geminiKey) == .works)
        #expect(await SummaryKeyProbe.check(provider: .openAI, key: openAIKey) == .works)
        #expect(await Credentials.deepgram(deepgramKey) == .works)

        // 2. Load real speech WAV fixture.
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: audioPath))
        let speech = try #require(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: speech)
        let silenceFrames = AVAudioFrameCount(file.processingFormat.sampleRate * 2.5)
        let silence = try #require(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: silenceFrames))
        silence.frameLength = silenceFrames

        func feed(_ buffer: AVAudioPCMBuffer, to sink: LiveAudioBufferRelay.Sink) async throws {
            let slice = AVAudioFrameCount(buffer.format.sampleRate / 10)
            var offset: AVAudioFrameCount = 0
            while offset < buffer.frameLength {
                let frames = min(slice, buffer.frameLength - offset)
                let piece = try #require(AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: frames))
                piece.frameLength = frames
                for ch in 0..<Int(buffer.format.channelCount) {
                    if let src = buffer.floatChannelData?[ch], let dst = piece.floatChannelData?[ch] {
                        dst.update(from: src + Int(offset), count: Int(frames))
                    }
                }
                sink(piece)
                offset += frames
                try await Task.sleep(for: .milliseconds(60))
            }
        }

        let cases: [(LiveTranscriptionProvider, String, String)] = [
            (.gemini, "gemini-transcribe-live-1", geminiKey),
            (.openai, "gpt-live-transcribe", openAIKey),
            (.deepgram, "nova-3", deepgramKey),
            (.deepgram, "flux-general-multi", deepgramKey),
        ]

        for (provider, model, key) in cases {
            let updates = OSAllocatedUnfairLock<LiveTranscriptionCoordinator.Snapshot?>(initialState: nil)
            let attached = OSAllocatedUnfairLock<LiveTranscriptionCoordinator.SessionSinks?>(initialState: nil)
            let coordinator = LiveTranscriptionCoordinator()

            await coordinator.beginRecording(
                enabled: true,
                language: "auto",
                provider: provider,
                model: model,
                apiKey: key,
                update: { s in updates.withLock { $0 = s } },
                attach: { sinks in attached.withLock { $0 = sinks } })

            for _ in 0..<200 where attached.withLock({ $0 }) == nil {
                if case .error(let msg) = updates.withLock({ $0?.status }) {
                    Issue.record("\(provider.rawValue) (\(model)) failed to connect: \(msg)")
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            let maybeSinks = attached.withLock { $0 }
            let sinks = try #require(maybeSinks, "\(provider.rawValue) (\(model)) never attached sinks")

            // Stream real speech + silence to system track (avoids LiveEchoFilter hiding duplicate mic text).
            try await feed(speech, to: sinks.system)
            try await feed(silence, to: sinks.system)

            var transcriptText = ""
            for _ in 0..<120 {
                let blocks = (updates.withLock { $0?.entries } ?? []).compactMap { entry -> LiveTranscriptState.Block? in
                    if case .speech(let b) = entry, b.speaker == .them { return b }
                    return nil
                }
                transcriptText = blocks.map(\.text).joined(separator: " ")
                if !transcriptText.isEmpty && blocks.allSatisfy({ !$0.isProvisional }) {
                    break
                }
                try await Task.sleep(for: .milliseconds(100))
            }

            let finalSnap = try #require(updates.withLock { $0 })
            #expect(finalSnap.status == .live, "\(provider.rawValue) (\(model)) status was \(finalSnap.status)")
            #expect(!transcriptText.isEmpty, "\(provider.rawValue) (\(model)) produced empty transcript")
            print("[LIVE OK] \(provider.rawValue) (\(model)): \(transcriptText)")

            await coordinator.finishRecording()
        }
    }
}
