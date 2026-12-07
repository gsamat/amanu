import Foundation

struct QuitGate {
    enum Decision: Equatable {
        case quitNow
        case ask(elapsed: TimeInterval)
    }

    private let recordingElapsed: () -> TimeInterval?

    init(recordingElapsed: @escaping () -> TimeInterval? = { nil }) {
        self.recordingElapsed = recordingElapsed
    }

    func decide() -> Decision {
        recordingElapsed().map { .ask(elapsed: $0) } ?? .quitNow
    }
}
