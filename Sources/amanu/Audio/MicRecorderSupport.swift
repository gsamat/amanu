@preconcurrency import AVFoundation
import Foundation
import os.lock

extension MicRecorder {
    struct RestartLog {
        private(set) var entries: [Restart] = [], openIndex: Int?, gapSince: Date?
        @discardableResult mutating func open(at now: Date, lastBufferAt: Date?) -> Int {
            if let openIndex { return openIndex }
            entries.append(Restart(at: now))
            (openIndex, gapSince) = (entries.count - 1, lastBufferAt)
            return entries.count - 1
        }
        mutating func close(now: Date, carried: TimeInterval) -> TimeInterval? {
            guard let index = openIndex else { return nil }
            openIndex = nil
            defer { gapSince = nil }
            guard let since = gapSince else { return nil }
            let gap = now.timeIntervalSince(since) - carried
            entries[index].gapMs = Int((max(gap, 0) * 1000).rounded())
            return gap
        }
        mutating func notePadded(_ seconds: TimeInterval, forEntry index: Int) { update(index) { $0.paddedMs = Int(seconds * 1000) } }
        mutating func abandon() { (openIndex, gapSince) = (nil, nil) }
        mutating func update(_ index: Int, _ change: (inout Restart) -> Void) { if entries.indices.contains(index) { change(&entries[index]) } }
        func recent(within window: TimeInterval, of now: Date) -> Int { entries.indices.filter { $0 != openIndex && now.timeIntervalSince(entries[$0].at) < window }.count }
    }

    struct RefusedDevices {
        private var entries: [AudioObjectID: (until: Date, refusals: Int)] = [:]
        static let firstWait: TimeInterval = 60, longestWait: TimeInterval = 15 * 60
        static func wait(afterRefusals refusals: Int) -> TimeInterval { min(firstWait * pow(2, Double(max(0, min(refusals - 1, 16)))), longestWait) }
        mutating func refuse(_ device: AudioObjectID, at now: Date) {
            let refusals = (entries[device]?.refusals ?? 0) + 1
            entries[device] = (now.addingTimeInterval(Self.wait(afterRefusals: refusals)), refusals)
        }
        func isRefused(_ device: AudioObjectID, at now: Date) -> Bool { entries[device].map { now < $0.until } ?? false }
    }

    static let longestPad: TimeInterval = 10 * 60
    static func retryDelay(forAttempt attempt: Int) -> TimeInterval { min(2.0 * pow(2.0, Double(max(0, min(attempt - 1, 4)))), 10.0) }
    static func routeTarget(wanted: AudioObjectID?, fallback: AudioObjectID?, refused: RefusedDevices, now: Date) -> AudioObjectID? {
        wanted.flatMap { $0 != fallback && !refused.isRefused($0, at: now) ? $0 : nil } ?? fallback
    }
    static func attachWithFallbacks(voiceProcessing: Bool, attempt: (_ voiceProcessing: Bool) throws -> Void, failedOnChosenDevice: () -> Bool) throws {
        var lastError: Error?
        for voice in voiceProcessing ? [true, false] : [false] {
            for _ in 0..<2 {
                do {
                    try attempt(voice)
                    return
                } catch {
                    lastError = error
                    guard failedOnChosenDevice() else { break }
                }
            }
        }
        throw lastError ?? RecorderError.engineStartFailed(CocoaError(.featureUnsupported))
    }
    static func observeConfigurationChanges(in center: NotificationCenter = .default, deliver: @escaping @Sendable (_ poster: ObjectIdentifier?) -> Void) -> NSObjectProtocol {
        center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: nil) { note in
            let poster = note.object.map { ObjectIdentifier($0 as AnyObject) }
            DispatchQueue.main.async { deliver(poster) }
        }
    }

    final class Retiring: @unchecked Sendable {
        static let queue = DispatchQueue(label: "me.samat.amanu.mic-retire", qos: .userInitiated, attributes: .concurrent), patience: TimeInterval = 2
        private var object: AnyObject?
        init(_ object: AnyObject) { self.object = object }
        @discardableResult func release(on queue: DispatchQueue = Retiring.queue, waitingUpTo limit: TimeInterval = Retiring.patience) -> Bool {
            let gone = DispatchSemaphore(value: 0)
            queue.async {
                self.object = nil
                gone.signal()
            }
            return gone.wait(timeout: .now() + limit) == .success
        }
    }

    final class RebuildRunner: @unchecked Sendable {
        private let queue: DispatchQueue, generation = OSAllocatedUnfairLock(initialState: UInt64(0))
        init(queue: DispatchQueue = DispatchQueue(label: "me.samat.amanu.mic-rebuild", qos: .userInitiated, attributes: .concurrent)) { self.queue = queue }
        func isCurrent(_ token: UInt64) -> Bool { generation.withLock { $0 == token } }
        @discardableResult func invalidate() -> UInt64 {
            generation.withLock {
                $0 &+= 1
                return $0
            }
        }
        @discardableResult func run<Result: Sendable>(build: @escaping @Sendable (_ isCurrent: @escaping @Sendable () -> Bool) throws -> Result,
            discardStale: @escaping @Sendable (Result) -> Void, complete: @escaping @Sendable (Swift.Result<Result, Error>, UInt64) -> Void) -> UInt64 {
            let token = invalidate(), checkCurrent: @Sendable () -> Bool = { [weak self] in self?.isCurrent(token) ?? false }
            queue.async { [weak self] in
                guard checkCurrent() else { return }
                let outcome = Swift.Result { try build(checkCurrent) }
                guard checkCurrent() else {
                    if case .success(let built) = outcome { discardStale(built) }
                    return
                }
                DispatchQueue.main.async {
                    guard let self, self.isCurrent(token) else {
                        if case .success(let built) = outcome { self?.queue.async { discardStale(built) } }
                        return
                    }
                    complete(outcome, token)
                }
            }
            return token
        }
    }
}

final class TrackWriter: @unchecked Sendable {
    let file: AVAudioFile
    private let label: String, queue: DispatchQueue, queued = OSAllocatedUnfairLock(initialState: 0)
    init(file: AVAudioFile, label: String) {
        self.file = file
        self.label = label
        queue = DispatchQueue(label: "me.samat.amanu.\(label)-writer")
    }
    func drain() { queue.sync {} }
    private func report(_ message: String) { FileHandle.standardError.write(Data("\(label): \(message)\n".utf8)) }
    private func append(_ buffer: AVAudioPCMBuffer) { do { try file.write(from: buffer) } catch { report("track write failed: \(error)") } }
    func write(_ buffer: AVAudioPCMBuffer, after silence: AVAudioFrameCount = 0) {
        let deferred = queued.withLock { count -> Bool in
            guard silence > 0 || count > 0 else { return false }
            count += 1
            return true
        }
        guard deferred else { return append(buffer) }
        guard let copy = Self.copy(buffer) else {
            queued.withLock { $0 -= 1 }
            return report("couldn't copy a buffer to write after a gap — dropped")
        }
        queue.async { [self] in
            writeSilence(frames: silence)
            append(copy)
            queued.withLock { $0 -= 1 }
        }
    }
    private func writeSilence(frames: AVAudioFrameCount) {
        let format = file.processingFormat, chunk = AVAudioFrameCount(format.sampleRate)
        guard frames > 0, let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
        block.frameLength = chunk
        for buffer in UnsafeMutableAudioBufferListPointer(block.mutableAudioBufferList) { if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) } }
        var remaining = frames
        while remaining > 0 {
            block.frameLength = min(remaining, chunk)
            append(block)
            remaining -= block.frameLength
        }
    }
    static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: max(buffer.frameLength, 1)) else { return nil }
        copy.frameLength = buffer.frameLength
        let from = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        for (source, destination) in zip(from, UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)) {
            guard let src = source.mData, let dst = destination.mData else { return nil }
            memcpy(dst, src, Int(min(source.mDataByteSize, destination.mDataByteSize)))
        }
        return copy
    }
}
