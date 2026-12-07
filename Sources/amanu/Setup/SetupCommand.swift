import ArgumentParser
import Foundation

struct Setup: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Open the permissions and transcription setup window.")

    func run() throws {
        let recording = DoctorReport.checkLiveRecording(Config.resolveRoot(cliOverride: nil))
        if case .warn = recording.status { DoctorReport.print([recording]) }
        SetupState.reset()
        if MainActor.assumeIsolated({ SetupRequest.askRunningApp() }) { return }
        try Run.parse([]).run()
    }
}

enum SetupRequest {
    private static let show = Notification.Name("me.samat.amanu.show-setup")
    private static let acknowledged = Notification.Name("me.samat.amanu.show-setup-ack")

    @MainActor private final class Reply { var arrived = false }

    @MainActor
    static func askRunningApp(timeout: TimeInterval = 4) -> Bool {
        let center = DistributedNotificationCenter.default()
        let requestID = UUID().uuidString
        let reply = Reply()
        let token = center.addObserver(forName: acknowledged, object: requestID, queue: .main) { _ in
            MainActor.assumeIsolated { reply.arrived = true }
        }
        defer { center.removeObserver(token) }
        center.postNotificationName(show, object: requestID, deliverImmediately: true)
        let deadline = Date().addingTimeInterval(timeout)
        while !reply.arrived, Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.05)))
        }
        return reply.arrived
    }

    @MainActor
    static func observe(_ action: @escaping @MainActor () -> Void) -> NSObjectProtocol {
        let center = DistributedNotificationCenter.default()
        return center.addObserver(forName: show, object: nil, queue: .main) { note in
            let requestID = note.object as? String
            MainActor.assumeIsolated {
                center.postNotificationName(acknowledged, object: requestID, deliverImmediately: true)
                action()
            }
        }
    }
}
