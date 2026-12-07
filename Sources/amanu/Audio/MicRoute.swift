import CoreAudio
import Foundation

enum MicRoute {
    struct Device: Equatable {
        let id: AudioObjectID
        let name: String?
    }

    static func preferred(callApps families: [String]) -> Device? {
        let inputs = AudioProcesses.matching(families: families)
            .filter(\.runningInput)
            .flatMap(AudioProcesses.inputDevices(of:))
            .filter(AudioDevices.hasInput)
            .map { Device(id: $0, name: AudioDevices.name(of: $0)) }
        let fallback = AudioDevices.defaultInput().map { Device(id: $0, name: AudioDevices.name(of: $0)) }
        return choose(callAppInputs: inputs, default: fallback)
    }

    static func choose(callAppInputs: [Device], default fallback: Device?) -> Device? {
        guard !callAppInputs.isEmpty else { return fallback }
        if let fallback, callAppInputs.contains(fallback) { return fallback }
        return callAppInputs[0]
    }
}
