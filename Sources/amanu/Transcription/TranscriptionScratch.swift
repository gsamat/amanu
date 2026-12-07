import Foundation

enum TranscriptionScratch {
    static let echoFolderPrefix = ".transcription-aec-"
    static let sliceFolder = "openai-slices"
    static let derivedAudio = [
        TranscriptionInputs.mixedFile, "mixed.tmp.m4a",
        TranscriptionInputs.multichannelFile, TranscriptionInputs.multichannelTemporary,
    ]

    static func items(in dir: URL, includingDerivedAudio: Bool = false) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var found = ProviderCache.files(in: dir)
            + names.filter { $0.hasPrefix(echoFolderPrefix) || $0 == sliceFolder }.map { dir.appendingPathComponent($0) }
        if includingDerivedAudio {
            found += names.filter(derivedAudio.contains).map { dir.appendingPathComponent($0) }
        }
        return found.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    @discardableResult
    static func remove(in dir: URL, includingDerivedAudio: Bool = false) -> [String] {
        let removed = items(in: dir, includingDerivedAudio: includingDerivedAudio).compactMap { url in
            (try? FileManager.default.removeItem(at: url)) != nil ? url.lastPathComponent : nil
        }
        if !removed.isEmpty {
            appendSessionLog("removed what transcribing left behind: \(removed.joined(separator: ", "))", to: dir)
        }
        return removed
    }
}
