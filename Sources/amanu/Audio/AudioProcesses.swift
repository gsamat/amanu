import AppKit
import CoreAudio
import Foundation

/// The system's per-process audio objects (macOS 14.4+), which are how amanu
/// answers both of its questions about other apps: who is holding the
/// microphone, and whose output should end up on the far-end track.
enum AudioProcesses {
    struct Process {
        /// The Core Audio object — what a tap description wants.
        let object: AudioObjectID
        let pid: pid_t
        let bundleID: String
        /// Display name, falling back to the executable's own name for
        /// processes AppKit knows nothing about. Never "pid 39277": these
        /// names reach folder names, where a number says nothing.
        let name: String
        let runningInput: Bool
        let runningOutput: Bool
    }

    /// Every audio process except our own — our capture must never be evidence
    /// about anyone else, and tapping ourselves would be a feedback loop.
    static func all() -> [Process]? {
        guard #available(macOS 14.4, *), let objects = processObjectList() else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier

        return objects.compactMap { object in
            describe(object, ownPID: ownPID, knownRunningInput: nil, queryRunningOutput: true)
        }
    }

    /// Only audio processes currently holding an input stream, skipping our own.
    ///
    /// Auto-record polls this once a second while idle, so checking
    /// `kAudioProcessPropertyIsRunningInput` first avoids per-process PID,
    /// retained `CFString` bundle-id, `NSRunningApplication`, `proc_name`, and
    /// output-state queries for every silent audio client on the system (#64).
    static func runningInput() -> [Process]? {
        guard #available(macOS 14.4, *), let objects = processObjectList() else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return collectRunningInput(
            objects: objects,
            isRunningInput: { (uint32($0, kAudioProcessPropertyIsRunningInput) ?? 0) != 0 },
            describe: { describe($0, ownPID: ownPID, knownRunningInput: true, queryRunningOutput: false) }
        )
    }

    /// Pure selection loop for `runningInput()`, exposed so tests can verify
    /// that idle audio objects never trigger metadata or AppKit queries.
    static func collectRunningInput(
        objects: [AudioObjectID],
        isRunningInput: (AudioObjectID) -> Bool,
        describe: (AudioObjectID) -> Process?
    ) -> [Process] {
        objects.compactMap { object in
            guard isRunningInput(object) else { return nil }
            return describe(object)
        }
    }

    private static func describe(
        _ object: AudioObjectID,
        ownPID: pid_t,
        knownRunningInput: Bool?,
        queryRunningOutput: Bool
    ) -> Process? {
        guard let raw = uint32(object, kAudioProcessPropertyPID) else { return nil }
        let pid = pid_t(bitPattern: raw)
        guard pid != ownPID else { return nil }

        let app = NSRunningApplication(processIdentifier: pid)
        let bundleID = string(object, kAudioProcessPropertyBundleID)
            ?? app?.bundleIdentifier
            ?? ""
        let name = app?.localizedName
            ?? executableName(pid: pid)
            ?? bundleID.split(separator: ".").last.map(String.init)
            ?? ""
        let runningInput = knownRunningInput
            ?? ((uint32(object, kAudioProcessPropertyIsRunningInput) ?? 0) != 0)
        let runningOutput = queryRunningOutput
            && ((uint32(object, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0)
        return Process(
            object: object,
            pid: pid,
            bundleID: bundleID,
            name: name,
            runningInput: runningInput,
            runningOutput: runningOutput
        )
    }

    /// Every process belonging to one of these families.
    ///
    /// A family is a bundle-id prefix — prefixes, not exact ids, because the
    /// process that plays a call's audio is rarely the one you'd name: Chrome
    /// renders it in `com.google.Chrome.helper.Renderer`, Teams and Zoom each
    /// ship several helpers, and matching the family catches all of them,
    /// including the ones not making any noise yet. Settings may also name
    /// the app or its helper; a process with no bundle id (a command-line
    /// tool) is matched by its executable name.
    static func matching(families: [String]) -> [Process] {
        guard let processes = all() else { return [] }
        return matching(families: families, in: processes)
    }

    /// The selection itself, over a given list — the same rule, without asking
    /// the system, so it can be tested.
    static func matching(families: [String], in processes: [Process]) -> [Process] {
        guard !families.isEmpty else { return [] }
        return processes.filter { belongs($0, to: families) }
    }

    /// Settings accept bundle-id prefixes or display names. A Chromium helper
    /// can also be named after its browser: "Comet" includes "Comet Helper"
    /// and "Comet Helper (Renderer)", but never "Cometary".
    static func belongs(_ process: Process, to families: [String]) -> Bool {
        var names = [process.name]
        if process.bundleID.range(of: ".helper", options: .caseInsensitive) != nil,
           let helper = process.name.range(of: " Helper", options: .caseInsensitive) {
            let suffix = process.name[helper.upperBound...]
            if suffix.isEmpty || (suffix.hasPrefix(" (") && suffix.hasSuffix(")")) {
                names.append(String(process.name[..<helper.lowerBound]))
                names.append(String(process.name[..<helper.upperBound]))
            }
        }
        return families.contains { entry in
            let entry = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty else { return false }
            return (!process.bundleID.isEmpty && process.bundleID.hasPrefix(entry))
                || names.contains { $0.caseInsensitiveCompare(entry) == .orderedSame }
        }
    }

    /// The family a process belongs to: the app's own id rather than its
    /// helper's, so tapping "Chrome" doesn't mean tapping one renderer.
    ///
    /// Derived by matching configured bundle-id prefixes first (display names
    /// must never become tap identifiers), then by dropping a trailing
    /// `.helper…` segment, and finally, for a process with no bundle id, by
    /// falling back to its executable name.
    static func family(of process: Process, knownApps: [String]) -> String? {
        guard !process.bundleID.isEmpty else {
            return process.name.isEmpty ? nil : process.name
        }
        if let known = knownApps.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty && process.bundleID.hasPrefix($0) }) {
            return known
        }
        if let range = process.bundleID.range(of: ".helper", options: [.caseInsensitive]) {
            return String(process.bundleID[..<range.lowerBound])
        }
        return process.bundleID
    }

    /// The devices a process is running input on — which microphone the call
    /// app is actually listening to, asked of the system rather than inferred
    /// from whatever happens to be the default.
    ///
    /// A process doing duplex I/O lists its output device here too (amanu's
    /// own voice-processing capture reports the speakers alongside the
    /// microphone), so callers filter by `AudioDevices.hasInput`.
    static func inputDevices(of process: Process) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyDevices,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(process.object, &address, 0, nil, &size) == noErr,
              size > 0
        else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(process.object, &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids
    }

    // MARK: -

    @available(macOS 14.4, *)
    private static func processObjectList() -> [AudioObjectID]? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size
        ) == noErr, size > 0 else { return nil }

        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        let status = ids.withUnsafeMutableBytes { raw -> OSStatus in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, raw.baseAddress!
            )
        }
        guard status == noErr else { return nil }
        return ids
    }

    private static func uint32(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else {
            return nil
        }
        return value
    }

    private static func string(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        // These properties follow Core Foundation's create rule — the string
        // comes back retained and is ours to release, which is what
        // takeRetainedValue does.
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let value
        else { return nil }
        let string = value.takeRetainedValue() as String
        return string.isEmpty ? nil : string
    }

    private static func executableName(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        // `proc_name` null-terminates, so stop at the terminator rather than
        // decoding all 256 bytes — the rest of the buffer is zeroes, and
        // handing them to String is what the deprecated `init(cString:)` did.
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }
}

@_silgen_name("proc_name")
private func proc_name(_ pid: Int32, _ buffer: UnsafeMutablePointer<CChar>, _ size: UInt32) -> Int32
