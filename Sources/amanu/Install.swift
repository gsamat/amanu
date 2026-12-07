import ArgumentParser
import Foundation

struct Install: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start amanu at login, or stop it starting.")

    @Flag(name: .long, help: "Register amanu to start at login.")
    var launchAtLogin: Bool = false

    @Flag(name: .long, help: "Stop amanu starting at login.")
    var uninstall: Bool = false

    func run() throws {
        if launchAtLogin == uninstall {
            FileHandle.standardError.write(Data("specify exactly one of --launch-at-login or --uninstall\n".utf8))
            throw ExitCode(64)
        }
        guard Runtime.supportsPersistentFeatures else {
            throw CleanExit.message("this copy cannot stay at its current path — put Amanu.app in /Applications and run it from there.")
        }

        if uninstall {
            try LoginItem.unregister()
            print("✓ amanu will no longer start at login")
            return
        }
        let state = try LoginItem.register()
        print(state == .needsApproval
            ? "! registered — allow amanu in System Settings → General → Login Items"
            : "✓ amanu will start at login")
    }
}
