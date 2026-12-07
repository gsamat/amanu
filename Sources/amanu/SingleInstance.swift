import AppKit
import Foundation

enum SingleInstance {
    private static let ping = Notification.Name("me.samat.amanu.activate")
    private static let pong = Notification.Name("me.samat.amanu.activate-ack")

    @MainActor
    private final class Reply { var arrived = false }

    @MainActor
    static func handOverToRunningCopy(timeout: TimeInterval = 4) -> Bool {
        let center = DistributedNotificationCenter.default()
        let requestID = UUID().uuidString
        let reply = Reply()
        let token = center.addObserver(forName: pong, object: requestID, queue: .main) { _ in
            MainActor.assumeIsolated { reply.arrived = true }
        }
        defer { center.removeObserver(token) }

        center.postNotificationName(ping, object: requestID, deliverImmediately: true)

        let deadline = Date().addingTimeInterval(timeout)
        while !reply.arrived, Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.05)))
        }
        return reply.arrived
    }

    @MainActor
    static func observe(_ activate: @escaping @MainActor () -> Void) -> NSObjectProtocol {
        let center = DistributedNotificationCenter.default()
        return center.addObserver(forName: ping, object: nil, queue: .main) { note in
            let requestID = note.object as? String
            MainActor.assumeIsolated {
                center.postNotificationName(pong, object: requestID, deliverImmediately: true)
                NSApp.activate(ignoringOtherApps: true)
                activate()
            }
        }
    }
}
