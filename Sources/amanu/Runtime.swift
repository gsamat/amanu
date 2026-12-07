import AppKit
import Foundation

enum Runtime {
    static var appBundle: Bundle? {
        if Bundle.main.bundleURL.pathExtension == "app" { return Bundle.main }
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let bundleURL = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return bundleURL.pathExtension == "app" ? Bundle(url: bundleURL) : nil
    }

    static var isBundled: Bool { appBundle != nil }
    static var bundleURL: URL? { appBundle?.bundleURL }

    static var supportsPersistentFeatures: Bool {
        guard let bundleURL else { return false }
        return ApplicationRelocation.supportsPersistentFeatures(
            bundleURL: bundleURL, volumeIsReadOnly: ApplicationRelocation.volumeIsReadOnly(at: bundleURL))
    }

    static var executableURL: URL {
        (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    }

    static let handOffMarker = "AMANU_OPENED_BY_AMANU"

    static func startedThroughLaunchServices(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["XPC_SERVICE_NAME"]?.hasPrefix("application.") ?? false
    }

    static func shouldHandOffToBundle(bundle: Bundle?, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        bundle != nil && environment[handOffMarker] == nil && !startedThroughLaunchServices(environment: environment)
    }

    @MainActor
    static func handOffToBundle(_ bundle: Bundle, arguments: [String] = []) -> Bool {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.arguments = arguments
        configuration.createsNewApplicationInstance = false
        configuration.activates = true
        configuration.environment = [handOffMarker: "1"]
        return openApplication(at: bundle.bundleURL, configuration: configuration)
    }

    @MainActor
    static func openApplication(at url: URL, configuration: NSWorkspace.OpenConfiguration) -> Bool {
        final class Answer: @unchecked Sendable { var launched = false }
        let answer = Answer()
        let finished = DispatchSemaphore(value: 0)
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, _ in
            answer.launched = app != nil
            finished.signal()
        }
        return finished.wait(timeout: .now() + 20) == .success && answer.launched
    }

    static func meaningfulArguments(_ arguments: [String]) -> [String] {
        var kept: [String] = []
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            index += 1
            if argument.hasPrefix("-psn_") { continue }
            if argument.hasPrefix("-NS") || argument.hasPrefix("-Apple") {
                if index < arguments.endIndex, !arguments[index].hasPrefix("-") { index += 1 }
                continue
            }
            kept.append(argument)
        }
        return kept
    }
}
