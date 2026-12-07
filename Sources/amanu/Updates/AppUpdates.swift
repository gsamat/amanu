import AppKit
import Sparkle

final class AppUpdates: NSObject, SPUUpdaterDelegate {
    private var controller: SPUStandardUpdaterController?
    private let gate: UpdateGate

    var isAvailable: Bool { controller != nil }

    @MainActor
    init(gate: UpdateGate) {
        self.gate = gate
        super.init()
        guard Runtime.supportsPersistentFeatures else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    }

    @MainActor func checkForUpdates() { controller?.checkForUpdates(nil) }
    @MainActor func recordingDidFinish() { gate.recordingDidFinish() }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        let kind: UpdateGate.Check = switch updateCheck {
        case .updates: .userInitiated
        case .updatesInBackground: .background
        case .updateInformation: .informationOnly
        @unknown default: .background
        }
        guard MainActor.assumeIsolated({ gate.mayCheck(kind) }) else {
            throw NSError(
                domain: "me.samat.amanu.updates",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "amanu is recording; the update check can wait."]
            )
        }
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        MainActor.assumeIsolated { gate.postponeInstallIfRecording(installHandler) }
    }
}
