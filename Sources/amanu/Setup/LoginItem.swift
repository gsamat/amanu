import Foundation
import ServiceManagement

enum LoginItem {
    enum State: Equatable { case enabled, notRegistered, needsApproval, unavailable }

    static var isAvailable: Bool { Runtime.supportsPersistentFeatures }

    static func status() -> State {
        ThisTurn.answer("login item") {
            guard Runtime.supportsPersistentFeatures else { return State.unavailable }
            switch SMAppService.mainApp.status {
            case .enabled: return .enabled
            case .requiresApproval: return .needsApproval
            case .notRegistered, .notFound: return .notRegistered
            @unknown default: return .notRegistered
            }
        }
    }

    @discardableResult static func register() throws -> State { try mutate { try SMAppService.mainApp.register() } }
    @discardableResult static func unregister() throws -> State { try mutate { try SMAppService.mainApp.unregister() } }
    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }

    private static func mutate(_ action: () throws -> Void) throws -> State {
        guard Runtime.supportsPersistentFeatures else { return .unavailable }
        try action()
        ThisTurn.forget()
        return status()
    }
}
