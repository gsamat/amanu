import AVFoundation
import AppKit
import EventKit
import Foundation

@MainActor enum SetupPermissions {
    enum State: Equatable { case granted, denied, notAsked, unknown }
    enum SystemAudioResult: Equatable { case heard, silent, refused(String) }
    enum Pane: String { case microphone = "Privacy_Microphone", systemAudio = "Privacy_ScreenCapture", calendar = "Privacy_Calendars" }

    static func microphone() -> State {
        ThisTurn.answer("microphone") {
            let status = AVCaptureDevice.authorizationStatus(for: .audio)
            return status == .authorized ? State.granted : status == .notDetermined ? .notAsked : .denied
        }
    }

    static func requestMicrophone() async -> State {
        guard microphone() == .notAsked else { return microphone() }
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        ThisTurn.forget()
        let answer = microphone()
        Analytics.track(answer == .granted ? .micGranted : .micDenied)
        return answer
    }

    static func calendar() -> State {
        ThisTurn.answer("calendar") {
            let status = EKEventStore.authorizationStatus(for: .event)
            return status == .fullAccess ? State.granted : status == .notDetermined ? .notAsked : .denied
        }
    }

    static func requestCalendar(using store: EKEventStore = EKEventStore()) async -> State {
        guard calendar() == .notAsked else { return calendar() }
        let granted = (try? await store.requestFullAccessToEvents()) ?? false
        ThisTurn.forget()
        return granted ? .granted : calendar()
    }

    nonisolated static func needsStartAtLogin(loginItem: LoginItem.State) -> Bool { loginItem == .notRegistered || loginItem == .needsApproval }
    static var needsStartAtLogin: Bool { needsStartAtLogin(loginItem: LoginItem.status()) }
    nonisolated static func needsSystemAudioTest(_ result: SystemAudioResult?) -> Bool { result != .heard }
    nonisolated static let systemAudioMemory: TimeInterval = 30 * 24 * 60 * 60
    nonisolated static func rememberedSystemAudio(heardAt: Date?, now: Date = Date(), memory: TimeInterval = systemAudioMemory) -> SystemAudioResult? {
        guard let heardAt, now.timeIntervalSince(heardAt) <= memory, heardAt <= now else { return nil }
        return .heard
    }

    static func testSystemAudio() async -> SystemAudioResult {
        let recorder = SystemAudioRecorder()
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("amanu-tap-test-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: scratch) }
        do {
            try recorder.start(writingTo: scratch, scope: .everything)
        } catch {
            Analytics.track(.systemAudioSilent, [.reason: .text(Analytics.Reason.refused.rawValue)])
            return .refused("\(error)")
        }
        await playTone()
        recorder.stop()
        let result: SystemAudioResult = recorder.lastSoundAt == nil ? .silent : .heard
        Analytics.track(result == .heard ? .systemAudioHeard : .systemAudioSilent)
        return result
    }

    private static func playTone(seconds: Double = 0.9, frequency: Double = 440) async {
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: engine.outputNode.inputFormat(forBus: 0).sampleRate, channels: 2) else { return }
        let frames = AVAudioFrameCount(format.sampleRate * seconds)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        let fade = Double(frames) * 0.05
        for channel in 0..<Int(format.channelCount) {
            guard let samples = buffer.floatChannelData?[channel] else { continue }
            for frame in 0..<Int(frames) {
                let pos = Double(frame)
                samples[frame] = Float(0.15 * min(1, min(pos, Double(frames) - pos) / fade) * sin(2 * .pi * frequency * pos / format.sampleRate))
            }
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        guard (try? engine.start()) != nil else { return }
        defer { engine.stop() }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            player.scheduleBuffer(buffer, at: nil, options: []) { continuation.resume() }
            player.play()
        }
        try? await Task.sleep(for: .milliseconds(400))
    }

    static func openSettings(_ pane: Pane) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane.rawValue)") { NSWorkspace.shared.open(url) }
    }
}
