import AppKit
import CoreAudio
import Foundation

enum AudioProcesses {
    struct Process { let object: AudioObjectID, pid: pid_t, bundleID: String, name: String, runningInput: Bool, runningOutput: Bool }
    static func all() -> [Process]? {
        guard #available(macOS 14.4, *), let objects = objectList(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else { return nil }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return objects.compactMap { object -> Process? in
            guard let pid = uint32(object, kAudioProcessPropertyPID).map(pid_t.init(bitPattern:)), pid != ownPID else { return nil }
            let app = NSRunningApplication(processIdentifier: pid)
            let bundleID = string(object, kAudioProcessPropertyBundleID) ?? app?.bundleIdentifier ?? ""
            let name = app?.localizedName ?? executableName(pid: pid) ?? bundleID.split(separator: ".").last.map(String.init) ?? ""
            return Process(object: object, pid: pid, bundleID: bundleID, name: name, runningInput: (uint32(object, kAudioProcessPropertyIsRunningInput) ?? 0) != 0, runningOutput: (uint32(object, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0)
        }
    }
    static func matching(families: [String]) -> [Process] { all().map { matching(families: families, in: $0) } ?? [] }
    static func matching(families: [String], in processes: [Process]) -> [Process] { families.isEmpty ? [] : processes.filter { belongs($0, to: families) } }
    static func belongs(_ process: Process, to families: [String]) -> Bool {
        var names = [process.name]
        if process.bundleID.range(of: ".helper", options: .caseInsensitive) != nil, let helper = process.name.range(of: " Helper", options: .caseInsensitive) {
            let suffix = process.name[helper.upperBound...]
            if suffix.isEmpty || (suffix.hasPrefix(" (") && suffix.hasSuffix(")")) {
                names += [String(process.name[..<helper.lowerBound]), String(process.name[..<helper.upperBound])]
            }
        }
        return families.contains {
            let entry = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !entry.isEmpty && ((!process.bundleID.isEmpty && process.bundleID.hasPrefix(entry)) || names.contains { $0.caseInsensitiveCompare(entry) == .orderedSame })
        }
    }
    static func family(of process: Process, knownApps: [String]) -> String? {
        guard !process.bundleID.isEmpty else { return process.name.isEmpty ? nil : process.name }
        if let known = knownApps.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty && process.bundleID.hasPrefix($0) }) { return known }
        return process.bundleID.range(of: ".helper", options: [.caseInsensitive]).map { String(process.bundleID[..<$0.lowerBound]) } ?? process.bundleID
    }
    static func inputDevices(of process: Process) -> [AudioObjectID] { objectList(process.object, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput) ?? [] }
    private static func propertyAddress(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }
    private static func objectList(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID]? {
        var address = propertyAddress(selector, scope: scope), size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr ? ids : nil
    }
    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = propertyAddress(selector), value: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }
    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = propertyAddress(selector), value: Unmanaged<CFString>? = nil, size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        let string = value.takeRetainedValue() as String
        return string.isEmpty ? nil : string
    }
    private static func executableName(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
    }
}

@_silgen_name("proc_name")
private func proc_name(_ pid: Int32, _ buffer: UnsafeMutablePointer<CChar>, _ size: UInt32) -> Int32
