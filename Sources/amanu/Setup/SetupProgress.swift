import Foundation

struct SetupProgress: Equatable {
    struct Machine: Equatable {
        var loginItem: LoginItem.State = .enabled
        var microphone: SetupPermissions.State = .granted
        var systemAudio: SetupPermissions.SystemAudioResult? = .heard
        var missingLocalModel: String?
        var localModelDownloading = false
        var liveModelWanted = false
        var liveModelReady = false
        var liveModelDownloading = false
        var summaryToolMissing = false
    }

    enum Step: Equatable { case startAtLogin, askMicrophone, testSystemAudio, downloadLocalModel, downloadLiveModel }

    enum Missing: Sendable, Equatable {
        case startAtLogin, microphone, systemAudio, localModel(String), liveModel, summaryTool

        static var parakeet: Missing { .localModel("parakeet") }

        var described: String {
            switch self {
            case .startAtLogin: localised("start at login", "запуск при входе")
            case .microphone: localised("microphone", "микрофон")
            case .systemAudio: localised("system audio", "звук системы")
            case .localModel(let engine): SetupProgress.modelName(engine)
            case .liveModel: localised("live model", "модель для расшифровки на лету")
            case .summaryTool: localised("something to summarise with", "чем писать саммари")
            }
        }

        var isLocalModel: Bool { if case .localModel = self { true } else { false } }
    }

    let machine: Machine

    init(_ machine: Machine) { self.machine = machine }

    private var needsStartAtLogin: Bool { SetupPermissions.needsStartAtLogin(loginItem: machine.loginItem) }

    var outstanding: [Missing] {
        var left: [Missing] = []
        if needsStartAtLogin { left.append(.startAtLogin) }
        if machine.microphone != .granted { left.append(.microphone) }
        if machine.systemAudio != .heard { left.append(.systemAudio) }
        if let engine = machine.missingLocalModel { left.append(.localModel(engine)) }
        if machine.liveModelWanted, !machine.liveModelReady { left.append(.liveModel) }
        if machine.summaryToolMissing { left.append(.summaryTool) }
        return left
    }

    var next: Step? {
        if needsStartAtLogin { return .startAtLogin }
        if machine.microphone == .notAsked { return .askMicrophone }
        if SetupPermissions.needsSystemAudioTest(machine.systemAudio) { return .testSystemAudio }
        if machine.missingLocalModel != nil, !machine.localModelDownloading { return .downloadLocalModel }
        if machine.liveModelWanted, !machine.liveModelReady, !machine.liveModelDownloading { return .downloadLiveModel }
        return nil
    }

    var isDownloading: Bool { machine.localModelDownloading || machine.liveModelDownloading }

    var nextTitle: String {
        if needsStartAtLogin {
            return machine.loginItem == .needsApproval
                ? localised("Open Login Items", "Открыть объекты входа")
                : localised("Start at login", "Запускать при входе")
        }
        if machine.microphone == .notAsked { return localised("Allow microphone", "Разрешить микрофон") }
        if SetupPermissions.needsSystemAudioTest(machine.systemAudio) { return localised("Allow and test", "Разрешить и проверить") }
        if machine.localModelDownloading { return localised("Downloading local model…", "Скачивается локальная модель…") }
        if outstanding.contains(where: \.isLocalModel) { return localised("Download local model", "Скачать локальную модель") }
        if machine.liveModelDownloading { return localised("Downloading live model…", "Скачивается модель…") }
        if outstanding.contains(.liveModel) { return localised("Download live model", "Скачать модель") }
        return localised("Done", "Готово")
    }

    var sentence: String { Self.sentence(for: outstanding) }

    static func sentence(for outstanding: [Missing]) -> String {
        let named = outstanding.map(\.described)
        return switch named.count {
        case 0: localised("Everything amanu needs is granted.", "Всё, что нужно amanu, разрешено.")
        case 1: localised("One thing left: ", "Осталось одно: ") + named[0]
        default: localised("Left: ", "Осталось: ") + named.joined(separator: ", ")
        }
    }

    static func modelName(_ engine: String) -> String {
        switch engine {
        case "whisper": "Whisper"
        case "gigaam": "GigaAM"
        default: "parakeet"
        }
    }
}
