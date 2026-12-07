import Foundation

@MainActor
final class SettingsApplier {
    struct Snapshot: Equatable {
        var liveTranscription: Bool
        var menuBarIcon: Bool
        var dockIcon: Bool
        var recordingsRoot: URL

        static func read() -> Snapshot {
            Snapshot(
                liveTranscription: Config.liveTranscriptionEnabled(),
                menuBarIcon: Config.menuBarIcon(),
                dockIcon: Config.dockIcon(),
                recordingsRoot: Config.resolveRoot(cliOverride: nil).standardizedFileURL)
        }
    }

    enum Change: Equatable {
        case liveTranscription(Bool)
        case icons
        case recordingsRoot(URL)
    }

    static func changes(from old: Snapshot, to new: Snapshot) -> [Change] {
        var found: [Change] = []
        if old.liveTranscription != new.liveTranscription { found.append(.liveTranscription(new.liveTranscription)) }
        if old.menuBarIcon != new.menuBarIcon || old.dockIcon != new.dockIcon { found.append(.icons) }
        if old.recordingsRoot != new.recordingsRoot { found.append(.recordingsRoot(new.recordingsRoot)) }
        return found
    }

    private(set) var applied: Snapshot
    private var watch: ConfigWatch.Token?
    private let apply: @MainActor (Change) -> Void
    private let always: @MainActor () -> Void

    init(apply: @escaping @MainActor (Change) -> Void, always: @escaping @MainActor () -> Void = {}) {
        applied = Snapshot.read()
        self.apply = apply
        self.always = always
        watch = ConfigWatch.observe { [weak self] in self?.configChanged() }
    }

    func configChanged() {
        guard !Config.settingsUnknown else {
            always()
            return
        }
        let now = Snapshot.read()
        let found = Self.changes(from: applied, to: now)
        applied = now
        for change in found { apply(change) }
        always()
    }
}
