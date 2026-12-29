import Foundation
import zlib

struct TinyASRModelStore: Sendable {
    static let id = "tinyasr-en-ru-uk"
    private static let revision = "c2e03f26442ab2e4b9e14c3919a85eede2f86d84"

    private static func asset(_ name: String, _ bytes: Int64, _ digest: String) -> VerifiedModelStore.Manifest {
        .init(id: name, fileName: name, revision: revision,
              downloadURL: URL(string: "https://raw.githubusercontent.com/dkaraush/tinyasr/\(revision)/models/\(name)")!,
              expectedBytes: bytes, sha256: digest)
    }

    private static let asr = asset("en-ru-uk.tzf.gz", 33_400_935,
        "5215d4e6c90b9c119f1267862d83833ba5b6ea9c28c5df4ebefe4265e26f2f53")
    private static let vad = asset("silero_vad.onnx.gz", 1_936_861,
        "4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13")
    private static let lid = asset("tinylid.bin.gz", 3_878_012,
        "3c5a84e8ef21c8245f07a9fe1f3ea2c0bf1366b2a2db7ecc26668d491ecf8e79")
    private static let assets = [asr, vad, lid]
    static let downloadBytes = assets.reduce(Int64(0)) { $0 + $1.expectedBytes }

    var directory: URL = Home.current.url
        .appendingPathComponent("Library/Application Support/amanu/models/tinyasr", isDirectory: true)

    private func store(_ asset: VerifiedModelStore.Manifest) -> VerifiedModelStore {
        VerifiedModelStore(directory: directory, manifest: asset) {
            try await ModelDownloader.download(source: $0, partial: $1, progress: $2)
        }
    }

    var bytesOnDisk: Int {
        guard Self.assets.allSatisfy({ store($0).bytesOnDisk == $0.expectedBytes }) else { return 0 }
        return Int(Self.downloadBytes)
    }

    func download(progress: @escaping VerifiedModelStore.ProgressHandler = { _ in }) async throws {
        var received: Int64 = 0
        for asset in Self.assets {
            try Task.checkCancellation()
            _ = try await store(asset).download { [received] update in
                progress(.init(receivedBytes: received + update.receivedBytes, totalBytes: Self.downloadBytes))
            }
            received += asset.expectedBytes
            progress(.init(receivedBytes: received, totalBytes: Self.downloadBytes))
        }
    }

    // Keep only verified archives on disk. The native API copies the inflated buffers.
    func unpack() throws -> (asr: [UInt8], vad: [UInt8], lid: [UInt8]) {
        func read(_ asset: VerifiedModelStore.Manifest, size: Int) throws -> [UInt8] {
            guard let file = gzopen(store(asset).modelURL.path, "rb") else { throw CocoaError(.fileReadUnknown) }
            defer { gzclose(file) }
            var bytes = [UInt8](repeating: 0, count: size)
            guard gzread(file, &bytes, UInt32(size)) == size else { throw CocoaError(.fileReadCorruptFile) }
            return bytes
        }
        return try (read(Self.asr, size: 38_257_705), read(Self.vad, size: 2_204_103),
                    read(Self.lid, size: 4_443_098))
    }
}
