import Foundation

/// The revision-pinned GigaAM-v4 model consumed by transcribe.cpp.
/// Downloading, verifying and sharing it is `VerifiedModelStore`'s job.
struct GigaAMModelStore: Sendable {
    typealias Manifest = VerifiedModelStore.Manifest
    typealias Progress = VerifiedModelStore.Progress
    typealias Error = VerifiedModelStore.Error
    typealias ProgressHandler = VerifiedModelStore.ProgressHandler
    typealias Downloader = VerifiedModelStore.Downloader

    /// Previous GigaAM-v3 weight file left on disk by older releases. Removed
    /// once v4 is installed (or when the user deletes GigaAM) so upgrades do
    /// not strand 260 MiB in Application Support.
    static let legacyFileNames = ["gigaam-v3-e2e-ctc-Q8_0.gguf"]

    // Q8_0 keeps the Zapformer + RNNT decoder fast while preserving
    // punctuation and Cyrillic casing at 243.3 MiB.
    static let defaultManifest = Manifest(
        id: "gigaam-v4-e2e-rnnt-q8_0",
        fileName: "gigaam-v4-e2e-rnnt-Q8_0.gguf",
        revision: "442d9ac7b0e71f6db48ad8021600a51bf48509c8",
        downloadURL: URL(string:
            "https://huggingface.co/handy-computer/gigaam-v4-e2e-rnnt-gguf/resolve/442d9ac7b0e71f6db48ad8021600a51bf48509c8/gigaam-v4-e2e-rnnt-Q8_0.gguf?download=true"
        )!,
        expectedBytes: 255_076_352,
        sha256: "debd6179b9948beba5c60c0944285e577f732610dd50dee1233884e4b46e3e29")

    static let advertisedDownloadBytes: Int64 = defaultManifest.expectedBytes

    private let store: VerifiedModelStore

    init(
        directory: URL = Home.current.url
            .appendingPathComponent("Library/Application Support/amanu/models/gigaam", isDirectory: true),
        manifest: Manifest = GigaAMModelStore.defaultManifest,
        downloader: @escaping Downloader = { try await ModelDownloader.download(source: $0, partial: $1, progress: $2) }
    ) {
        store = VerifiedModelStore(directory: directory, manifest: manifest, downloader: downloader)
    }

    var directory: URL { store.directory }
    var manifest: Manifest { store.manifest }
    var modelURL: URL { store.modelURL }
    var partialURL: URL { store.partialURL }
    var bytesOnDisk: Int { store.bytesOnDisk }

    func download(progress: @escaping ProgressHandler = { _ in }) async throws -> URL {
        let installed = try await store.download(progress: progress)
        removeLegacyFiles()
        return installed
    }

    func delete() throws {
        try store.delete()
        removeLegacyFiles()
    }

    private func removeLegacyFiles() {
        for legacy in Self.legacyFileNames where legacy != manifest.fileName {
            let base = directory.appendingPathComponent(legacy)
            for path in [base.path, base.path + ".partial", base.path + ".lock"]
            where FileManager.default.fileExists(atPath: path) {
                try? FileManager.default.removeItem(atPath: path)
            }
        }
    }
}
