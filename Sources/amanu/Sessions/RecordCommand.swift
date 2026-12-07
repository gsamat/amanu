import AppKit
import ArgumentParser
import Foundation

struct Record: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "record", abstract: "Start or stop recording in the running amanu.")

    @Argument(help: "start, stop, or toggle.")
    var action: RecordRequest.Action

    func run() throws {
        guard MainActor.assumeIsolated({ RecordRequest.askRunningApp(action) }) else {
            throw CleanExit.message("amanu isn't running. Start it from the Dock, or `launchctl kickstart gui/$(id -u)/me.samat.amanu`.")
        }
    }
}

enum RecordRequest {
    enum Action: String, ExpressibleByArgument, Sendable { case start, stop, toggle }

    private static let request = Notification.Name("me.samat.amanu.record")
    private static let acknowledged = Notification.Name("me.samat.amanu.record-ack")

    @MainActor
    private final class Reply { var arrived = false }

    private static func decode(_ object: String?) -> (id: String, action: Action)? {
        guard let parts = object?.split(separator: " ", maxSplits: 1), parts.count == 2,
              let action = Action(rawValue: String(parts[1])) else { return nil }
        return (String(parts[0]), action)
    }

    @MainActor
    static func askRunningApp(_ action: Action, timeout: TimeInterval = 4) -> Bool {
        let center = DistributedNotificationCenter.default()
        let requestID = UUID().uuidString
        let reply = Reply()
        let token = center.addObserver(forName: acknowledged, object: requestID, queue: .main) { _ in
            MainActor.assumeIsolated { reply.arrived = true }
        }
        defer { center.removeObserver(token) }
        center.postNotificationName(request, object: "\(requestID) \(action.rawValue)", deliverImmediately: true)
        let deadline = Date().addingTimeInterval(timeout)
        while !reply.arrived, Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: min(deadline, Date().addingTimeInterval(0.05)))
        }
        return reply.arrived
    }

    @MainActor
    static func observe(_ act: @escaping @MainActor (Action) -> Void) -> NSObjectProtocol {
        let center = DistributedNotificationCenter.default()
        return center.addObserver(forName: request, object: nil, queue: .main) { note in
            let object = note.object as? String
            MainActor.assumeIsolated {
                guard let (requestID, action) = decode(object) else { return }
                center.postNotificationName(acknowledged, object: requestID, deliverImmediately: true)
                act(action)
            }
        }
    }
}
