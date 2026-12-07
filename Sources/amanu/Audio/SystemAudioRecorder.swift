import AVFoundation
import CoreAudio
import Foundation
import os.lock

final class SystemAudioRecorder {
    enum Scope: Equatable { case everything, apps([String]) }
    enum RecorderError: Error, CustomStringConvertible {
        case tapCreationFailed(OSStatus), tapFormatUnreadable(OSStatus), aggregateCreationFailed(OSStatus)
        case ioProcCreationFailed(OSStatus), deviceStartFailed(OSStatus), fileCreationFailed(Error)
        var description: String {
            switch self {
            case .tapCreationFailed(let s): "process tap creation failed (OSStatus \(s)) — check System Settings → Privacy & Security → Screen & System Audio Recording"
            case .tapFormatUnreadable(let s): "couldn't read tap stream format (OSStatus \(s))"
            case .aggregateCreationFailed(let s): "aggregate device creation failed (OSStatus \(s))"
            case .ioProcCreationFailed(let s): "IO proc creation failed (OSStatus \(s))"
            case .deviceStartFailed(let s): "device start failed (OSStatus \(s))"
            case .fileCreationFailed(let e): "output file creation failed: \(e)"
            }
        }
    }

    private struct LockedState {
        var file: AVAudioFile?, firstBufferAt: Date?, lastSoundAt: Date?
        var levelMeasurable = true, muted = false, meter = AudioMeterPeak()
    }

    private(set) var scope: Scope = .everything, isRecording = false
    private var tappedObjects: [AudioObjectID] = [], refreshFailed = false, procID: AudioDeviceIOProcID?
    private var tapID = AudioObjectID(kAudioObjectUnknown), aggregateID = AudioObjectID(kAudioObjectUnknown)
    private let queue = DispatchQueue(label: "me.samat.amanu.system-tap"), liveAudio = LiveAudioBufferRelay(), state = OSAllocatedUnfairLock(initialState: LockedState())

    var firstBufferAt: Date? { state.withLock { $0.firstBufferAt } }
    var lastSoundAt: Date? { state.withLock { $0.lastSoundAt } }
    var levelMeasurable: Bool { state.withLock { $0.levelMeasurable } }
    func takeMeterPeak() -> Float? { state.withLock { $0.meter.take() } }
    func installLiveAudioSink(_ sink: LiveAudioBufferRelay.Sink?) { liveAudio.install(sink) }
    func setLiveAudioPaused(_ paused: Bool) { liveAudio.isPaused = paused }
    var isMuted: Bool {
        get { state.withLock { $0.muted } }
        set { state.withLock { ($0.muted, $0.meter) = (newValue, newValue ? AudioMeterPeak() : $0.meter) } }
    }

    func start(writingTo url: URL, scope: Scope = .everything) throws {
        guard !isRecording else { return }
        let (description, objects) = Self.describe(scope)
        (self.scope, tappedObjects) = (objects.isEmpty ? .everything : scope, objects)
        var newTapID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateProcessTap(description, &newTapID)
        guard status == noErr else { throw RecorderError.tapCreationFailed(status) }
        tapID = newTapID
        do {
            let format = try tapStreamFormat()
            try createAggregateDevice(tapUUID: description.uuid)
            let output: AVAudioFile
            do { output = try AVAudioFile(forWriting: url, settings: AudioFormats.pcmSettings(sampleRate: format.sampleRate, channels: format.channelCount), commonFormat: format.commonFormat, interleaved: format.isInterleaved) }
            catch { throw RecorderError.fileCreationFailed(error) }
            state.withLock { $0.file = output }
            try installIOProc(format: format)
        } catch {
            cleanup()
            throw error
        }
        isRecording = true
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        if let procID, aggregateID != kAudioObjectUnknown { AudioDeviceStop(aggregateID, procID) }
        cleanup()
        liveAudio.install(nil)
    }

    func refresh(scope newScope: Scope) {
        guard isRecording, tapID != kAudioObjectUnknown, case .apps = newScope else { return }
        let (description, objects) = Self.describe(newScope)
        guard !objects.isEmpty, objects != tappedObjects else { return }
        var address = Self.propertyAddress(kAudioTapPropertyDescription), value = description
        let status = withUnsafeMutablePointer(to: &value) { AudioObjectSetPropertyData(tapID, &address, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), $0) }
        guard status == noErr else {
            if !refreshFailed { Self.log("system tap: can't update the tapped processes (OSStatus \(status)) — keeping the ones it started with") }
            refreshFailed = true
            return
        }
        (tappedObjects, scope) = (objects, newScope)
        Self.log("system tap: now following \(objects.count) process(es)")
    }

    private static func log(_ message: String) { FileHandle.standardError.write(Data("\(message)\n".utf8)) }
    private static func propertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress { AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain) }
    private static func describe(_ scope: Scope) -> (CATapDescription, [AudioObjectID]) {
        var objects: [AudioObjectID] = [], bundleIDs: [String] = []
        if case .apps(let families) = scope {
            let processes = AudioProcesses.matching(families: families)
            (objects, bundleIDs) = (processes.map(\.object), Array(Set(processes.map(\.bundleID))).sorted())
            if objects.isEmpty { log("system tap: nothing running for \(families.joined(separator: ", ")) — recording all system audio instead") }
        }
        let description = objects.isEmpty ? CATapDescription(stereoGlobalTapButExcludeProcesses: []) : CATapDescription(stereoMixdownOfProcesses: objects)
        (description.name, description.isPrivate, description.muteBehavior) = ("amanu system tap", true, .unmuted)
        if !objects.isEmpty, #available(macOS 26.0, *) { (description.bundleIDs, description.isProcessRestoreEnabled) = (bundleIDs, true) }
        return (description, objects)
    }

    private func tapStreamFormat() throws -> AVAudioFormat {
        var address = Self.propertyAddress(kAudioTapPropertyFormat), asbd = AudioStreamBasicDescription(), size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &asbd)
        guard status == noErr, let format = AVAudioFormat(streamDescription: &asbd) else { throw RecorderError.tapFormatUnreadable(status) }
        return format
    }
    private func createAggregateDevice(tapUUID: UUID) throws {
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "amanu-tap", kAudioAggregateDeviceUIDKey: UUID().uuidString, kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false, kAudioAggregateDeviceTapAutoStartKey: true, kAudioAggregateDeviceSubDeviceListKey: [] as [[String: Any]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: tapUUID.uuidString, kAudioSubTapDriftCompensationKey: true]],
        ]
        var newAggregateID = AudioObjectID(kAudioObjectUnknown)
        let status = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &newAggregateID)
        guard status == noErr else { throw RecorderError.aggregateCreationFailed(status) }
        aggregateID = newAggregateID
    }
    private func installIOProc(format: AVAudioFormat) throws {
        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, inInputData, _, _, _ in
            guard let self, let file = self.state.withLockUnchecked({ s -> AVAudioFile? in
                guard let file = s.file else { return nil }
                if s.firstBufferAt == nil { s.firstBufferAt = Date() }
                return file
            }), let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: inInputData, deallocator: nil) else { return }
            self.writeTracked(buffer, to: file)
        }
        guard status == noErr, let procID else { throw RecorderError.ioProcCreationFailed(status) }
        status = AudioDeviceStart(aggregateID, procID)
        guard status == noErr else { throw RecorderError.deviceStartFailed(status) }
    }
    private func writeTracked(_ buffer: AVAudioPCMBuffer, to file: AVAudioFile) {
        let peak = AudioLevel.peak(of: buffer)
        let muted = state.withLock { s -> Bool in
            if let peak {
                if peak >= AudioLevel.speechThreshold { s.lastSoundAt = Date() }
                if !s.muted { s.meter.add(peak) }
            } else { s.levelMeasurable = false }
            return s.muted
        }
        guard let outgoing = muted ? AudioLevel.silence(like: buffer) : buffer else { return }
        do {
            try file.write(from: outgoing)
            liveAudio.forward(outgoing)
        } catch { Self.log("system track write failed: \(error)") }
    }
    private func destroy(_ id: inout AudioObjectID, with release: (AudioObjectID) -> OSStatus) {
        guard id != kAudioObjectUnknown else { return }
        _ = release(id)
        id = AudioObjectID(kAudioObjectUnknown)
    }
    private func cleanup() {
        if let procID, aggregateID != kAudioObjectUnknown { AudioDeviceDestroyIOProcID(aggregateID, procID) }
        procID = nil
        queue.sync {}
        destroy(&aggregateID, with: AudioHardwareDestroyAggregateDevice)
        destroy(&tapID, with: AudioHardwareDestroyProcessTap)
        state.withLock { ($0.file, $0.meter) = (nil, AudioMeterPeak()) }
    }
}
