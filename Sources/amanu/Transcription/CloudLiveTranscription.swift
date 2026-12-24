@preconcurrency import AVFoundation
import Foundation

enum LiveStreamEvent: Sendable, Equatable {
    case partial(String)
    case final(String)
    case segmentEnded
    case retractProvisional
}

enum CloudLiveError: LocalizedError, Equatable, Sendable {
    case missingAPIKey(LiveTranscriptionProvider)
    case invalidRequest(String)
    case handshakeTimeout(LiveTranscriptionProvider)
    case server(String)
    case connectionClosed

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            return localised(
                "no \(provider.displayName) API key — set it in Settings",
                "нет ключа \(provider.displayName) — добавьте в настройках")
        case .invalidRequest(let detail):
            return detail
        case .handshakeTimeout(let provider):
            return localised(
                "\(provider.displayName) did not respond in time",
                "\(provider.displayName) не ответил вовремя")
        case .server(let message):
            return message
        case .connectionClosed:
            return localised("connection closed", "соединение закрыто")
        }
    }
}

// MARK: - WebSocket transport seam

protocol LiveWebSocket: Sendable {
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func sendPing() async throws
    func close()
}

extension LiveWebSocket {
    func sendPing() async throws {}
}

typealias LiveWebSocketFactory = @Sendable (URLRequest) -> any LiveWebSocket

final class URLSessionLiveWebSocket: LiveWebSocket, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(request: URLRequest, session: URLSession = .shared) {
        self.task = session.webSocketTask(with: request)
        self.task.resume()
    }

    static func make(request: URLRequest) -> any LiveWebSocket {
        URLSessionLiveWebSocket(request: request)
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try await withTaskCancellationHandler {
            try await task.send(message)
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withTaskCancellationHandler {
            try await task.receive()
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    func sendPing() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                task.sendPing { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
        } onCancel: {
            task.cancel(with: .goingAway, reason: nil)
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

// MARK: - Audio resampler (Core Audio buffer -> mono Int16 PCM)

final class LivePCMConverter {
    private let targetFormat: AVAudioFormat
    private var converter: AVAudioConverter?
    private var sourceFormat: AVAudioFormat?

    init(sampleRate: Int) {
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: true
        )!
    }

    func convert(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0 else { return nil }
        if buffer.format.commonFormat == .pcmFormatInt16,
           buffer.format.channelCount == 1,
           buffer.format.sampleRate == targetFormat.sampleRate,
           let channel = buffer.int16ChannelData?[0] {
            return Data(bytes: channel, count: Int(buffer.frameLength) * MemoryLayout<Int16>.size)
        }

        // Collapse >2-channel aggregate/interface buffers into mono Float32 first,
        // because AVAudioConverter cannot always map arbitrary multi-channel layouts.
        let input: AVAudioPCMBuffer
        if buffer.format.channelCount > 2, let downmixed = Self.downmixToMonoFloat32(buffer) {
            input = downmixed
        } else {
            input = buffer
        }

        if converter == nil || sourceFormat != input.format {
            let built = AVAudioConverter(from: input.format, to: targetFormat)
            if let built, input.format.channelCount > 1 {
                built.downmix = true
                if built.channelMap.allSatisfy({ $0.intValue < 0 }) {
                    built.channelMap = [0]
                }
            }
            converter = built
            sourceFormat = input.format
        }
        guard let converter else { return nil }

        let ratio = targetFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio)) + 16
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            return nil
        }

        var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return input
        }
        guard error == nil,
              status == .haveData || status == .inputRanDry,
              output.frameLength > 0,
              let channel = output.int16ChannelData?[0]
        else { return nil }
        return Data(bytes: channel, count: Int(output.frameLength) * MemoryLayout<Int16>.size)
    }

    private static func downmixToMonoFloat32(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.format.commonFormat == .pcmFormatFloat32,
              let channels = buffer.floatChannelData,
              let monoFormat = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32,
                  sampleRate: buffer.format.sampleRate,
                  channels: 1,
                  interleaved: false),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
              let dst = mono.floatChannelData?[0]
        else { return nil }

        let count = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        let scale = 1.0 / Float(channelCount)
        mono.frameLength = buffer.frameLength

        if buffer.format.isInterleaved {
            let interleaved = channels[0]
            for frame in 0..<count {
                var sum: Float = 0
                let base = frame * channelCount
                for ch in 0..<channelCount { sum += interleaved[base + ch] }
                dst[frame] = sum * scale
            }
        } else {
            for frame in 0..<count {
                var sum: Float = 0
                for ch in 0..<channelCount { sum += channels[ch][frame] }
                dst[frame] = sum * scale
            }
        }
        return mono
    }
}

// MARK: - Protocol codecs

struct ParsedLiveMessage: Sendable, Equatable {
    var isSetupComplete = false
    var needsReconnect = false
    var events: [LiveStreamEvent] = []
}

protocol LiveProtocolCodec: Sendable {
    var provider: LiveTranscriptionProvider { get }
    var requiresSetupAck: Bool { get }
    var commitsOnPause: Bool { get }

    func makeRequest(apiKey: String, model: String, language: String?) throws -> URLRequest
    func setupMessage(model: String, language: String?) -> URLSessionWebSocketTask.Message?
    func audioMessage(pcm16: Data) -> URLSessionWebSocketTask.Message
    func commitMessage() -> URLSessionWebSocketTask.Message?
    func clearBufferMessage() -> URLSessionWebSocketTask.Message?
    func keepAliveMessage() -> URLSessionWebSocketTask.Message?
    func closeMessage() -> URLSessionWebSocketTask.Message?
    mutating func reset()
    mutating func parse(_ data: Data) throws -> ParsedLiveMessage
}

extension LiveProtocolCodec {
    func clearBufferMessage() -> URLSessionWebSocketTask.Message? { nil }
    mutating func reset() {}

    static func jsonMessage(_ object: [String: Any]) -> URLSessionWebSocketTask.Message {
        let data = (try? JSONSerialization.data(
            withJSONObject: object, options: [.withoutEscapingSlashes]
        )) ?? Data("{}".utf8)
        return .string(String(decoding: data, as: UTF8.self))
    }
}

// MARK: - Google Gemini Live (`gemini-transcribe-live-1`)

struct GeminiLiveCodec: LiveProtocolCodec {
    let provider: LiveTranscriptionProvider = .gemini
    let requiresSetupAck = true
    let commitsOnPause = false

    func makeRequest(apiKey: String, model: String, language: String?) throws -> URLRequest {
        guard let url = URL(
            string: "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        ) else {
            throw CloudLiveError.invalidRequest(
                localised("invalid Gemini endpoint URL", "некорректный URL Gemini"))
        }
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        return request
    }

    func setupMessage(model: String, language: String?) -> URLSessionWebSocketTask.Message? {
        let trimmed = model.liveTrimmed
        let qualifiedModel = trimmed.hasPrefix("models/") ? trimmed : "models/\(trimmed)"
        var transcription: [String: Any] = [:]
        if let iso = LiveTranscriptionLanguage.isoCode(for: language) {
            transcription["languageCodes"] = [iso]
        }
        return Self.jsonMessage([
            "setup": [
                "model": qualifiedModel,
                "generationConfig": ["responseModalities": ["TEXT"]],
                "inputAudioTranscription": transcription,
            ]
        ])
    }

    func audioMessage(pcm16: Data) -> URLSessionWebSocketTask.Message {
        Self.jsonMessage([
            "realtimeInput": [
                "audio": [
                    "mimeType": "audio/pcm;rate=16000",
                    "data": pcm16.base64EncodedString(),
                ]
            ]
        ])
    }

    func commitMessage() -> URLSessionWebSocketTask.Message? { nil }
    func keepAliveMessage() -> URLSessionWebSocketTask.Message? { nil }

    func closeMessage() -> URLSessionWebSocketTask.Message? {
        Self.jsonMessage(["realtimeInput": ["audioStreamEnd": true]])
    }

    mutating func parse(_ data: Data) throws -> ParsedLiveMessage {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ParsedLiveMessage()
        }
        if let error = json["error"] as? [String: Any],
           let message = error["message"] as? String {
            throw CloudLiveError.server(message)
        }
        var parsed = ParsedLiveMessage()
        if json["setupComplete"] != nil {
            parsed.isSetupComplete = true
        }
        if json["goAway"] != nil {
            parsed.needsReconnect = true
        }
        if let serverContent = json["serverContent"] as? [String: Any] {
            if let final = serverContent["inputTranscription"] as? [String: Any],
               let text = final["text"] as? String, !text.liveTrimmed.isEmpty {
                parsed.events.append(.final(text))
            }
            if let interim = serverContent["interimInputTranscription"] as? [String: Any],
               let text = interim["text"] as? String, !text.liveTrimmed.isEmpty {
                parsed.events.append(.partial(text))
            }
        }
        return parsed
    }
}

// MARK: - OpenAI Realtime Transcription (`gpt-live-transcribe`)

struct OpenAILiveCodec: LiveProtocolCodec {
    let provider: LiveTranscriptionProvider = .openai
    let requiresSetupAck = true
    let commitsOnPause = true

    private var activeItemID: String?
    private var accumulated = ""

    mutating func reset() {
        activeItemID = nil
        accumulated = ""
    }

    func makeRequest(apiKey: String, model: String, language: String?) throws -> URLRequest {
        guard let url = URL(string: "wss://api.openai.com/v1/realtime?intent=transcription") else {
            throw CloudLiveError.invalidRequest(
                localised("invalid OpenAI endpoint URL", "некорректный URL OpenAI"))
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    func setupMessage(model: String, language: String?) -> URLSessionWebSocketTask.Message? {
        var transcription: [String: Any] = ["model": model.liveTrimmed]
        if let iso = LiveTranscriptionLanguage.isoCode(for: language) {
            transcription["language"] = iso
        }
        return Self.jsonMessage([
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": ["type": "audio/pcm", "rate": 24_000],
                        "transcription": transcription,
                        "turn_detection": NSNull(),
                    ]
                ],
            ],
        ])
    }

    func audioMessage(pcm16: Data) -> URLSessionWebSocketTask.Message {
        Self.jsonMessage([
            "type": "input_audio_buffer.append",
            "audio": pcm16.base64EncodedString(),
        ])
    }

    func commitMessage() -> URLSessionWebSocketTask.Message? {
        Self.jsonMessage(["type": "input_audio_buffer.commit"])
    }

    func clearBufferMessage() -> URLSessionWebSocketTask.Message? {
        Self.jsonMessage(["type": "input_audio_buffer.clear"])
    }

    func keepAliveMessage() -> URLSessionWebSocketTask.Message? { nil }
    func closeMessage() -> URLSessionWebSocketTask.Message? { nil }

    mutating func parse(_ data: Data) throws -> ParsedLiveMessage {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String
        else { return ParsedLiveMessage() }

        var parsed = ParsedLiveMessage()
        switch type {
        case "session.updated":
            parsed.isSetupComplete = true

        case "error":
            let message = (json["error"] as? [String: Any])?["message"] as? String
                ?? localised(
                    "OpenAI realtime transcription failed",
                    "ошибка потоковой расшифровки OpenAI")
            throw CloudLiveError.server(message)

        case "conversation.item.input_audio_transcription.failed":
            let itemID = json["item_id"] as? String
            if itemID == nil || itemID == activeItemID {
                activeItemID = nil
                accumulated = ""
                parsed.events.append(.segmentEnded)
            }

        case "conversation.item.input_audio_transcription.delta":
            let itemID = json["item_id"] as? String
            if itemID != activeItemID {
                if activeItemID != nil {
                    parsed.events.append(.segmentEnded)
                }
                activeItemID = itemID
                accumulated = ""
            }
            if let delta = json["delta"] as? String {
                accumulated += delta
                let text = accumulated.liveTrimmed
                if !text.isEmpty {
                    parsed.events.append(.partial(text))
                }
            }

        case "conversation.item.input_audio_transcription.completed":
            let itemID = json["item_id"] as? String
            if let itemID, let active = activeItemID, itemID != active {
                return parsed
            }
            activeItemID = nil
            accumulated = ""
            if let transcript = json["transcript"] as? String, !transcript.liveTrimmed.isEmpty {
                parsed.events.append(.final(transcript))
            } else {
                parsed.events.append(.retractProvisional)
            }

        default:
            break
        }
        return parsed
    }
}

// MARK: - Deepgram Streaming (`nova-3` on /v1/listen and `flux-*` on /v2/listen)

struct DeepgramLiveCodec: LiveProtocolCodec {
    let provider: LiveTranscriptionProvider = .deepgram
    var requiresSetupAck: Bool { isFlux }
    let commitsOnPause = false
    let isFlux: Bool

    private var committedPrefix = ""

    init(isFlux: Bool = false) {
        self.isFlux = isFlux
    }

    mutating func reset() {
        committedPrefix = ""
    }

    func makeRequest(apiKey: String, model: String, language: String?) throws -> URLRequest {
        let trimmedModel = model.liveTrimmed
        var components = URLComponents()
        components.scheme = "wss"
        components.host = "api.deepgram.com"
        components.path = isFlux ? "/v2/listen" : "/v1/listen"
        if isFlux {
            var items = [
                URLQueryItem(name: "model", value: trimmedModel),
                URLQueryItem(name: "encoding", value: "linear16"),
                URLQueryItem(name: "sample_rate", value: "16000"),
            ]
            if trimmedModel.lowercased().contains("multi"),
               let iso = LiveTranscriptionLanguage.isoCode(for: language) {
                items.append(URLQueryItem(name: "language_hint", value: iso))
            }
            components.queryItems = items
        } else {
            let lang = LiveTranscriptionLanguage.isoCode(for: language) ?? "multi"
            components.queryItems = [
                URLQueryItem(name: "model", value: trimmedModel),
                URLQueryItem(name: "encoding", value: "linear16"),
                URLQueryItem(name: "sample_rate", value: "16000"),
                URLQueryItem(name: "channels", value: "1"),
                URLQueryItem(name: "interim_results", value: "true"),
                URLQueryItem(name: "punctuate", value: "true"),
                URLQueryItem(name: "smart_format", value: "true"),
                URLQueryItem(name: "endpointing", value: "300"),
                URLQueryItem(name: "utterance_end_ms", value: "1000"),
                URLQueryItem(name: "language", value: lang),
            ]
        }
        guard let url = components.url else {
            throw CloudLiveError.invalidRequest(
                localised("invalid Deepgram endpoint URL", "некорректный URL Deepgram"))
        }
        var request = URLRequest(url: url)
        request.setValue("Token \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    func setupMessage(model: String, language: String?) -> URLSessionWebSocketTask.Message? { nil }

    func audioMessage(pcm16: Data) -> URLSessionWebSocketTask.Message {
        .data(pcm16)
    }

    func commitMessage() -> URLSessionWebSocketTask.Message? { nil }

    func keepAliveMessage() -> URLSessionWebSocketTask.Message? {
        isFlux ? nil : Self.jsonMessage(["type": "KeepAlive"])
    }

    func closeMessage() -> URLSessionWebSocketTask.Message? {
        Self.jsonMessage(["type": "CloseStream"])
    }

    mutating func parse(_ data: Data) throws -> ParsedLiveMessage {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ParsedLiveMessage()
        }
        if let err = (json["err_msg"] as? String) ?? (json["description"] as? String),
           (json["type"] as? String)?.lowercased() == "error" || json["err_code"] != nil {
            throw CloudLiveError.server(err)
        }

        var parsed = ParsedLiveMessage()
        let type = json["type"] as? String

        if type == "Connected" {
            parsed.isSetupComplete = true
            return parsed
        }

        if type == "TurnInfo" {
            let event = json["event"] as? String ?? ""
            let transcript = (json["transcript"] as? String)?.liveTrimmed ?? ""
            if event == "EndOfTurn" {
                parsed.events.append(transcript.isEmpty ? .retractProvisional : .final(transcript))
            } else if !transcript.isEmpty {
                parsed.events.append(.partial(transcript))
            }
            return parsed
        }

        if type == "UtteranceEnd" {
            if !committedPrefix.isEmpty {
                parsed.events.append(.final(committedPrefix))
                committedPrefix = ""
            } else {
                parsed.events.append(.segmentEnded)
            }
            return parsed
        }

        guard type == "Results",
              let channel = json["channel"] as? [String: Any],
              let alternatives = channel["alternatives"] as? [[String: Any]],
              let transcript = (alternatives.first?["transcript"] as? String)?.liveTrimmed
        else { return parsed }

        let isFinal = json["is_final"] as? Bool ?? false
        let speechFinal = json["speech_final"] as? Bool ?? false

        if speechFinal {
            let combined: String
            if transcript.isEmpty {
                combined = committedPrefix
            } else {
                combined = committedPrefix.isEmpty ? transcript : "\(committedPrefix) \(transcript)"
            }
            committedPrefix = ""
            parsed.events.append(combined.isEmpty ? .retractProvisional : .final(combined))
        } else if isFinal {
            if !transcript.isEmpty {
                committedPrefix = committedPrefix.isEmpty
                    ? transcript
                    : "\(committedPrefix) \(transcript)"
            }
            if !committedPrefix.isEmpty {
                parsed.events.append(.partial(committedPrefix))
            }
        } else if !transcript.isEmpty {
            let combined = committedPrefix.isEmpty
                ? transcript
                : "\(committedPrefix) \(transcript)"
            parsed.events.append(.partial(combined))
        }
        return parsed
    }
}

// MARK: - Shared Cloud WebSocket Stream Runner

actor CloudLiveStream {
    let provider: LiveTranscriptionProvider
    let commitsOnPause: Bool

    private let model: String
    private let apiKey: String
    private let language: String?
    private let webSocketFactory: LiveWebSocketFactory
    private let maxReconnectAttempts: Int

    private var codec: any LiveProtocolCodec
    private var socket: any LiveWebSocket
    private let converter: LivePCMConverter
    private var receiveTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private var lastAudioSentAt = Date()
    private var hasAudioSinceCommit = false
    private var hasAudibleAudioSinceCommit = false
    private var isClosed = false
    private var isDraining = false
    private var reconnecting = false

    init(
        provider: LiveTranscriptionProvider,
        model: String,
        apiKey: String,
        language: String?,
        maxReconnectAttempts: Int = 4,
        webSocketFactory: @escaping LiveWebSocketFactory = URLSessionLiveWebSocket.make
    ) throws {
        let trimmedModel = model.liveTrimmed
        let codec = Self.makeCodec(provider: provider, model: trimmedModel)
        let request = try codec.makeRequest(apiKey: apiKey, model: trimmedModel, language: language)
        self.provider = provider
        self.model = trimmedModel
        self.apiKey = apiKey
        self.language = language
        self.webSocketFactory = webSocketFactory
        self.maxReconnectAttempts = maxReconnectAttempts
        self.commitsOnPause = codec.commitsOnPause
        self.codec = codec
        self.socket = webSocketFactory(request)
        self.converter = LivePCMConverter(sampleRate: provider.sampleRate)
    }

    private static func makeCodec(
        provider: LiveTranscriptionProvider, model: String
    ) -> any LiveProtocolCodec {
        switch provider {
        case .gemini: return GeminiLiveCodec()
        case .openai: return OpenAILiveCodec()
        case .deepgram: return DeepgramLiveCodec(isFlux: model.lowercased().hasPrefix("flux"))
        case .local: preconditionFailure("Local provider does not use CloudLiveStream")
        }
    }

    /// Completes the provider's handshake (if required) and starts receiving
    /// transcript events sequentially in the background.
    func start(
        onEvent: @escaping @Sendable (LiveStreamEvent) async -> Void,
        onError: @escaping @Sendable (Error) async -> Void
    ) async throws {
        try await performHandshake(on: socket, onEvent: onEvent)
        guard !isClosed, !Task.isCancelled else {
            socket.close()
            throw CancellationError()
        }

        receiveTask = Task { [weak self] in
            guard let self else { return }
            await self.receiveLoop(onEvent: onEvent, onError: onError)
        }
        keepAliveTask = Task { [weak self] in
            guard let self else { return }
            await self.keepAliveLoop()
        }
    }

    /// Send one captured audio buffer. Transport errors on a dropped socket
    /// are absorbed here so `receiveLoop` can perform bounded reconnects
    /// instead of terminating live captions on the first transient blip.
    func send(_ buffer: AVAudioPCMBuffer) async throws {
        guard !isClosed, !isDraining, !reconnecting,
              let pcm16 = converter.convert(buffer), !pcm16.isEmpty
        else { return }
        let peak = AudioLevel.peak(of: buffer)
        let audible = peak.map { $0 >= AudioLevel.speechThreshold } ?? true
        lastAudioSentAt = Date()
        let activeSocket = socket
        let message = codec.audioMessage(pcm16: pcm16)
        do {
            try await activeSocket.send(message)
            hasAudioSinceCommit = true
            if audible { hasAudibleAudioSinceCommit = true }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Let `receiveLoop` own reconnect and terminal error reporting.
        }
    }

    /// Whether audible speech has been uploaded since the last commit or clear,
    /// so short utterances that haven't produced an early server delta still
    /// get committed at the end of a turn.
    func hasAudibleAudioToCommit() -> Bool {
        hasAudioSinceCommit && hasAudibleAudioSinceCommit
    }

    @discardableResult
    func commitPause() async throws -> Bool {
        guard !isClosed, !isDraining, !reconnecting, commitsOnPause, hasAudioSinceCommit,
              let message = codec.commitMessage()
        else { return false }
        let activeSocket = socket
        do {
            try await activeSocket.send(message)
            hasAudioSinceCommit = false
            hasAudibleAudioSinceCommit = false
            return true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return false
        }
    }

    func clearIdleBuffer() async {
        guard !isClosed, !isDraining, !reconnecting, commitsOnPause, hasAudioSinceCommit,
              let message = codec.clearBufferMessage()
        else { return }
        let activeSocket = socket
        if (try? await activeSocket.send(message)) != nil {
            hasAudioSinceCommit = false
            hasAudibleAudioSinceCommit = false
        }
    }

    /// Flushes remaining audio and briefly drains final server events before
    /// closing the socket, so the last spoken words before Stop land in the
    /// live preview without ever stalling longer than `timeout`.
    func drainAndClose(timeout: Duration = .milliseconds(800)) async {
        guard !isClosed else { return }
        isDraining = true
        keepAliveTask?.cancel()
        keepAliveTask = nil

        let currentSocket = socket
        let flushMessage: URLSessionWebSocketTask.Message? =
            (commitsOnPause && hasAudioSinceCommit)
            ? codec.commitMessage()
            : codec.closeMessage()
        if let flushMessage {
            hasAudioSinceCommit = false
            hasAudibleAudioSinceCommit = false
            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await currentSocket.send(flushMessage) }
                group.addTask { try? await Task.sleep(for: .milliseconds(300)) }
                _ = await group.next()
                group.cancelAll()
            }
        }
        if let activeReceive = receiveTask {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await activeReceive.value }
                group.addTask {
                    try? await Task.sleep(for: timeout)
                    activeReceive.cancel()
                    currentSocket.close()
                }
                _ = await group.next()
                group.cancelAll()
            }
        }
        await close()
    }

    func close() async {
        guard !isClosed else { return }
        isClosed = true
        isDraining = false
        keepAliveTask?.cancel()
        keepAliveTask = nil
        receiveTask?.cancel()
        receiveTask = nil

        let currentSocket = socket
        if let closeMessage = codec.closeMessage() {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await currentSocket.send(closeMessage) }
                group.addTask { try? await Task.sleep(for: .milliseconds(400)) }
                _ = await group.next()
                group.cancelAll()
            }
        }
        currentSocket.close()
    }

    private func performHandshake(
        on activeSocket: any LiveWebSocket,
        onEvent: @escaping @Sendable (LiveStreamEvent) async -> Void
    ) async throws {
        let provider = self.provider
        let setup = codec.setupMessage(model: model, language: language)
        let needsAck = codec.requiresSetupAck

        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [self] in
                    if let setup {
                        try await activeSocket.send(setup)
                    }
                    if needsAck {
                        while !Task.isCancelled {
                            let data = try Self.payload(from: try await activeSocket.receive())
                            if await self.isClosed || Task.isCancelled { throw CancellationError() }
                            let parsed = try await self.parseIncoming(data)
                            for event in parsed.events {
                                if await self.isClosed || Task.isCancelled { throw CancellationError() }
                                await onEvent(event)
                            }
                            if parsed.isSetupComplete { return }
                        }
                    } else {
                        try await activeSocket.sendPing()
                    }
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(15))
                    activeSocket.close()
                    throw CloudLiveError.handshakeTimeout(provider)
                }
                try await group.next()
                group.cancelAll()
            }
        } onCancel: {
            activeSocket.close()
        }
    }

    private func receiveLoop(
        onEvent: @escaping @Sendable (LiveStreamEvent) async -> Void,
        onError: @escaping @Sendable (Error) async -> Void
    ) async {
        var consecutiveFailures = 0
        while !Task.isCancelled && !isClosed {
            let activeSocket = socket
            do {
                let data = try Self.payload(from: try await activeSocket.receive())
                guard !isClosed, !Task.isCancelled else { return }
                let parsed = try parseIncoming(data)
                consecutiveFailures = 0
                for event in parsed.events {
                    guard !isClosed, !Task.isCancelled else { return }
                    await onEvent(event)
                }
                if parsed.needsReconnect {
                    await onEvent(.segmentEnded)
                    try await reconnect(onEvent: onEvent)
                }
            } catch is CancellationError {
                return
            } catch let error as CloudLiveError {
                guard !isClosed, !isDraining, !Task.isCancelled else { return }
                await onError(error)
                return
            } catch {
                guard !isClosed, !isDraining, !Task.isCancelled else { return }
                consecutiveFailures += 1
                guard consecutiveFailures <= maxReconnectAttempts else {
                    await onError(error)
                    return
                }
                await onEvent(.segmentEnded)
                let delay = min(Double(consecutiveFailures), 3.0)
                try? await Task.sleep(for: .seconds(delay))
                guard !isClosed, !Task.isCancelled else { return }
                do {
                    try await reconnect(onEvent: onEvent)
                    consecutiveFailures = 0
                } catch is CancellationError {
                    return
                } catch let cloudError as CloudLiveError {
                    await onError(cloudError)
                    return
                } catch {
                    if consecutiveFailures >= maxReconnectAttempts {
                        await onError(error)
                        return
                    }
                }
            }
        }
    }

    private func reconnect(
        onEvent: @escaping @Sendable (LiveStreamEvent) async -> Void
    ) async throws {
        reconnecting = true
        defer { reconnecting = false }
        let oldSocket = socket
        oldSocket.close()
        codec.reset()
        hasAudioSinceCommit = false
        hasAudibleAudioSinceCommit = false
        let request = try codec.makeRequest(apiKey: apiKey, model: model, language: language)
        let fresh = webSocketFactory(request)
        socket = fresh
        lastAudioSentAt = Date()
        try await performHandshake(on: fresh, onEvent: onEvent)
    }

    private func keepAliveLoop() async {
        while !Task.isCancelled && !isClosed {
            do {
                try await Task.sleep(for: .seconds(3))
            } catch { return }
            guard !isClosed, !reconnecting else { continue }
            let idle = Date().timeIntervalSince(lastAudioSentAt)
            let activeSocket = socket
            if let keepAlive = codec.keepAliveMessage(), idle >= 5 {
                lastAudioSentAt = Date()
                try? await activeSocket.send(keepAlive)
            } else if codec.keepAliveMessage() == nil, idle >= 15 {
                lastAudioSentAt = Date()
                try? await activeSocket.sendPing()
            }
        }
    }

    private func parseIncoming(_ data: Data) throws -> ParsedLiveMessage {
        try codec.parse(data)
    }

    private static func payload(from message: URLSessionWebSocketTask.Message) throws -> Data {
        switch message {
        case .string(let text): return Data(text.utf8)
        case .data(let data): return data
        @unknown default: return Data()
        }
    }
}

private extension String {
    var liveTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
