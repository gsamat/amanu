import FluidAudio
import Foundation

struct ModelStorage {
    struct Model: Equatable {
        enum Kind: Equatable { case parakeet, whisper, gigaAM, live }
        let kind: Kind, name: String, directory: URL, bytes: Int, advertisedBytes: Int
        var isDownloaded: Bool { bytes > 0 }
    }
    private let live: LiveTranscriptionModelStore, whisper: WhisperModelStore, gigaAM: GigaAMModelStore, parakeetCache: @Sendable (AsrModelVersion) -> URL
    init(live: LiveTranscriptionModelStore = LiveTranscriptionModelStore(), whisper: WhisperModelStore = WhisperModelStore(), gigaAM: GigaAMModelStore = GigaAMModelStore(), parakeetCache: @escaping @Sendable (AsrModelVersion) -> URL = { AsrModels.defaultCacheDirectory(for: $0) }) {
        self.live = live
        self.whisper = whisper
        self.gigaAM = gigaAM
        self.parakeetCache = parakeetCache
    }
    func all(configured: AsrModelVersion = ParakeetEngine.configuredVersion(), appleSilicon: Bool = Platform.supportsAppleSiliconModels) -> [Model] {
        let parakeets = appleSilicon
            ? [parakeet(version: configured)] + [AsrModelVersion.v3, .v2].filter { $0 != configured }.map(parakeet).filter(\.isDownloaded)
            : [AsrModelVersion.v3, .v2].map(parakeet).filter(\.isDownloaded)
        let live = liveModel()
        return parakeets + [whisperModel(), gigaAMModel()] + (appleSilicon || live.isDownloaded ? [live] : [])
    }
    func parakeet(version: AsrModelVersion) -> Model {
        let directory = parakeetCache(version)
        return Model(kind: .parakeet, name: "parakeet \(version == .v2 ? "v2" : "v3")", directory: directory, bytes: Self.bytes(of: directory), advertisedBytes: 460 * 1_048_576)
    }
    func whisperModel() -> Model { Model(kind: .whisper, name: "Whisper large-v3-turbo", directory: whisper.directory, bytes: whisper.bytesOnDisk, advertisedBytes: Int(WhisperModelStore.advertisedDownloadBytes)) }
    func gigaAMModel() -> Model { Model(kind: .gigaAM, name: "GigaAM v3", directory: gigaAM.directory, bytes: gigaAM.bytesOnDisk, advertisedBytes: Int(GigaAMModelStore.advertisedDownloadBytes)) }
    func liveModel() -> Model { Model(kind: .live, name: "NVIDIA nemotron", directory: live.modelDirectory, bytes: Self.bytes(of: live.modelDirectory), advertisedBytes: 600 * 1_048_576) }
    func total(_ models: [Model]) -> Int { models.reduce(0) { $0 + $1.bytes } }
    func delete(_ model: Model) throws { if FileManager.default.fileExists(atPath: model.directory.path) { try FileManager.default.removeItem(at: model.directory) } }
    static func updatesAfterDeleting(_ kind: Model.Kind, choice: TranscriptionChoice, liveEnabled: Bool) -> [(path: [String], value: Any?)] {
        if kind == .live { return liveEnabled ? [(["live_transcription", "enabled"], nil)] : [] }
        let deleted = kind == .parakeet ? "parakeet" : kind == .whisper ? "whisper" : "gigaam"
        guard choice.local, choice.localEngine == deleted else { return [] }
        return TranscriptionChoice(cloud: choice.cloud, local: false, provider: choice.provider, localEngine: choice.localEngine).updates
    }
    static func describe(bytes: Int) -> String {
        let megabytes = Double(bytes) / 1_048_576
        if megabytes < 1024 { return localised("\(Int(megabytes.rounded())) MB", "\(Int(megabytes.rounded())) МБ") }
        let gigabytes = String(format: "%.1f", megabytes / 1024)
        return localised("\(gigabytes) GB", gigabytes.replacingOccurrences(of: ".", with: ",") + " ГБ")
    }
    static func bytes(of directory: URL) -> Int {
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total = 0
        for case let url as URL in walker { total += (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0 }
        return total
    }
}
