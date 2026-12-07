import Foundation

@MainActor
final class UpdateGate {
    enum Check {
        case userInitiated, background, informationOnly
    }

    private let isRecording: () -> Bool
    private var postponedInstall: (() -> Void)?

    init(isRecording: @escaping () -> Bool) { self.isRecording = isRecording }

    func mayCheck(_ check: Check) -> Bool {
        switch check {
        case .background: !isRecording()
        case .userInitiated, .informationOnly: true
        }
    }

    func postponeInstallIfRecording(_ install: @escaping () -> Void) -> Bool {
        guard isRecording() else { return false }
        postponedInstall = install
        return true
    }

    func recordingDidFinish() {
        guard let install = postponedInstall else { return }
        postponedInstall = nil
        install()
    }

    var hasPostponedInstall: Bool { postponedInstall != nil }
}
