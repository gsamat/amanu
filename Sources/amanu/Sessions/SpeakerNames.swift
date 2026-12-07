import Foundation

struct SpeakerNames: Codable {
    enum Source: String, Codable {
        case account, config, model, manual

        var described: String {
            switch self {
            case .account: localised("account", "учётка")
            case .config: localised("config", "конфиг")
            case .model: localised("model", "модель")
            case .manual: localised("manual", "вручную")
            }
        }
    }

    struct Entry: Codable {
        var name: String?
        var source: Source
        var confidence: String? = nil
        var quote: String? = nil
        var at_ms: Int? = nil
    }

    static let file = "speakers.json"

    var created_at: String = ISO8601DateFormatter().string(from: Date())
    var backend: String? = nil
    var model: String? = nil
    var speakers: [String: Entry] = [:]

    static func read(from dir: URL) -> SpeakerNames? {
        (try? Data(contentsOf: dir.appendingPathComponent(file)))
            .flatMap { try? JSONDecoder().decode(SpeakerNames.self, from: $0) }
    }

    func write(to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: dir.appendingPathComponent(Self.file), options: .atomic)
    }

    func name(for label: String) -> String { speakers[label]?.name ?? label }

    static func described(label: String) -> String {
        let parts = label.split(separator: " ", maxSplits: 1)
        guard let head = parts.first else { return label }
        let rest = parts.count > 1 ? " " + parts[1] : ""
        return switch head {
        case "me": localised("me", "я") + rest
        case "them": localised("them", "они") + rest
        default: label
        }
    }

    var manual: [String: Entry] { speakers.filter { $0.value.source == .manual } }
    var namedCount: Int { speakers.values.count { $0.name != nil } }

    func merged(with fresh: SpeakerNames) -> SpeakerNames {
        var result = fresh
        for (label, entry) in speakers {
            if entry.source == .manual || (entry.name != nil && result.speakers[label]?.name == nil) {
                result.speakers[label] = entry
            }
        }
        return result
    }
}
