import AppKit
import Foundation
import UserNotifications

enum Notifications {
    static var usesNotificationCenter: Bool { Runtime.isBundled }

    private static let sessionKey = "me.samat.amanu.session"
    @MainActor private static var authorization: Task<Bool, Never>?
    @MainActor private static var delegate: Delegate?

    @MainActor
    static func install(onOpen: @escaping @MainActor (URL?) -> Void) {
        guard usesNotificationCenter else { return }
        let delegate = Delegate(onOpen: onOpen)
        Self.delegate = delegate
        UNUserNotificationCenter.current().delegate = delegate
    }

    @MainActor
    static func post(title: String, body: String, opening session: URL?, replacing identifier: String? = nil) {
        guard usesNotificationCenter else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let session { content.userInfo = [sessionKey: session.path] }

        let request = authorization ?? Task { () -> Bool in
            (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
        }
        authorization = request

        Task {
            guard await request.value else { return }
            try? await UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: identifier ?? UUID().uuidString, content: content, trigger: nil))
        }
    }

    static func session(in userInfo: [AnyHashable: Any]) -> URL? {
        (userInfo[sessionKey] as? String).map { URL(fileURLWithPath: $0) }
    }

    @MainActor
    private final class Delegate: NSObject, UNUserNotificationCenterDelegate {
        private let onOpen: @MainActor (URL?) -> Void

        init(onOpen: @escaping @MainActor (URL?) -> Void) { self.onOpen = onOpen }

        nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
            [.banner, .list]
        }

        nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
            let folder = Notifications.session(in: response.notification.request.content.userInfo)
            await MainActor.run {
                NSApp.activate(ignoringOtherApps: true)
                onOpen(folder)
            }
        }
    }
}

func notifyUser(title: String, body: String, opening session: URL? = nil, replacing identifier: String? = nil) {
    Task { @MainActor in Notifications.post(title: title, body: body, opening: session, replacing: identifier) }
}
