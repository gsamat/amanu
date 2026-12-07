import FluidAudio
import Foundation

struct LiveTranscriptionModelStore: Sendable {
    static let chunkMilliseconds = 1120
    let root: URL

    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("FluidAudio", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    var modelDirectory: URL {
        root.appendingPathComponent(Repo.nemotronMultilingual.folderName, isDirectory: true)
    }

    func variantDirectory(language: String) -> URL {
        modelDirectory
            .appendingPathComponent(StreamingNemotronMultilingualAsrManager.languageDirectory(for: language), isDirectory: true)
            .appendingPathComponent("\(Self.chunkMilliseconds)ms", isDirectory: true)
    }

    func isReady(language: String) -> Bool {
        let dir = variantDirectory(language: language)
        let exists: (String) -> Bool = { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
        let hasModel: (String) -> Bool = { exists("\($0).mlmodelc") || exists("\($0).mlpackage") }
        guard exists("metadata.json"), exists("tokenizer.json"), hasModel("encoder") else { return false }
        let fused = ["decoder_joint_argmax", "decoder_joint_noencproj", "decoder_joint"].contains(where: hasModel)
        return fused || (hasModel("decoder") && hasModel("joint"))
    }

    @discardableResult
    func download(language: String, progress: (@Sendable (Double) -> Void)? = nil) async throws -> URL {
        if !isReady(language: language) {
            try? FileManager.default.removeItem(at: variantDirectory(language: language).appendingPathComponent("metadata.json"))
        }
        return try await StreamingNemotronMultilingualAsrManager.downloadVariant(
            languageCode: language, chunkMs: Self.chunkMilliseconds, to: root
        ) { progress?($0.fractionCompleted) }
    }
}
