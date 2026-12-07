import CryptoKit
import Foundation

actor MediaImportCoordinator {
    struct Imported: Sendable { let source: URL, session: URL }
    struct Duplicate: Sendable { let source: URL, existingSession: URL }
    struct Failure: Sendable { let source: URL, message: String }
    struct Result: Sendable { var imported: [Imported] = [], duplicates: [Duplicate] = [], failures: [Failure] = [], cancelled = false }
    struct Update: Sendable {
        enum Stage: Sendable { case checking, normalizing }
        let source: URL, index: Int, total: Int, stage: Stage, fraction: Double?
    }
    private enum OneOutcome { case imported(URL), duplicate(URL) }

    private let root: URL, normalizer: any MediaNormalizing, now: @Sendable () -> Date
    private var cancellationRequested = false, activeHash: Task<String, Error>?, activeNormalization: Task<Void, Error>?

    init(root: URL, normalizer: any MediaNormalizing = MediaNormalizer(), now: @escaping @Sendable () -> Date = Date.init, removingStaleStaging: Bool = true) {
        self.root = root.standardizedFileURL.resolvingSymlinksInPath()
        self.normalizer = normalizer
        self.now = now
        if removingStaleStaging, let entries = try? FileManager.default.contentsOfDirectory(at: self.root, includingPropertiesForKeys: [.isDirectoryKey]) {
            for entry in entries where entry.lastPathComponent.hasPrefix(".import-") { try? FileManager.default.removeItem(at: entry) }
        }
    }

    func importFiles(_ sources: [URL], progress: @escaping @Sendable (Update) -> Void = { _ in }) async -> Result {
        cancellationRequested = false
        var result = Result()
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (offset, source) in sources.enumerated() {
            do {
                try checkCancellation()
                switch try await importOne(source, index: offset + 1, total: sources.count, progress: progress) {
                case .imported(let session): result.imported.append(Imported(source: source, session: session))
                case .duplicate(let session): result.duplicates.append(Duplicate(source: source, existingSession: session))
                }
            } catch is CancellationError {
                result.cancelled = true
                break
            } catch {
                result.failures.append(Failure(source: source, message: "\(error)"))
            }
        }
        activeNormalization = nil
        activeHash = nil
        return result
    }

    func cancel() {
        cancellationRequested = true
        activeHash?.cancel()
        activeNormalization?.cancel()
    }

    private func importOne(_ source: URL, index: Int, total: Int, progress: @escaping @Sendable (Update) -> Void) async throws -> OneOutcome {
        progress(Update(source: source, index: index, total: total, stage: .checking, fraction: nil))
        let probe = try await normalizer.probe(source)
        try checkCancellation()
        let hashing = Task { try await Self.sha256(of: source) }
        activeHash = hashing
        let digest = try await hashing.value
        activeHash = nil
        try checkCancellation()
        if let existing = existingSession(with: digest, bytes: probe.sourceBytes) { return .duplicate(existing) }
        let staging = root.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: staging) } }
        let audio = staging.appendingPathComponent("source.m4a")
        let task = Task { [normalizer] in
            try await normalizer.normalize(source, to: audio) { progress(Update(source: source, index: index, total: total, stage: .normalizing, fraction: $0)) }
        }
        activeNormalization = task
        defer { activeNormalization = nil }
        try await task.value
        try checkCancellation()
        let importedAt = now(), timestamp = ISO8601DateFormatter().string(from: importedAt)
        let meta: [String: Any] = [
            "title": source.deletingPathExtension().lastPathComponent, "started": timestamp, "ended": timestamp,
            "duration_seconds": max(1, Int(probe.duration.rounded(.up))), "trigger": "import", "stop_reason": "import",
            "files": ["source": "source.m4a"], "start_offset_ms": ["source": 0], "compressed": true,
            "import": ["original_filename": source.lastPathComponent, "source_bytes": probe.sourceBytes, "sha256": digest],
        ]
        try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
            .write(to: staging.appendingPathComponent("meta.json"), options: .atomic)
        try checkCancellation()
        let destination = uniqueDestination(for: source, at: importedAt)
        try FileManager.default.moveItem(at: staging, to: destination)
        published = true
        return .imported(destination.standardizedFileURL.resolvingSymlinksInPath())
    }

    private func checkCancellation() throws { if cancellationRequested || Task.isCancelled { throw CancellationError() } }

    private func existingSession(with digest: String, bytes: Int64) -> URL? {
        (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))?.first { dir in
            guard let imported = SessionState.read(dir)?["import"] as? [String: Any], imported["sha256"] as? String == digest else { return false }
            return (imported["source_bytes"] as? NSNumber)?.int64Value == bytes
        }
    }

    private func uniqueDestination(for source: URL, at date: Date) -> URL {
        let p = Calendar(identifier: .gregorian).dateComponents(in: .current, from: date)
        let stamp = String(format: "%04d.%02d.%02d-%02d%02d", p.year ?? 0, p.month ?? 0, p.day ?? 0, p.hour ?? 0, p.minute ?? 0)
        let title = String(source.deletingPathExtension().lastPathComponent
            .components(separatedBy: CharacterSet(charactersIn: "/:\n\r\t"))
            .joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
        let base = title.isEmpty ? "\(stamp) Import" : "\(stamp) \(title)"
        var candidate = root.appendingPathComponent(base, isDirectory: true), suffix = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = root.appendingPathComponent("\(base)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        return candidate
    }

    private static func sha256(of source: URL) async throws -> String {
        let worker = Task.detached(priority: .utility) {
            let file = try FileHandle(forReadingFrom: source)
            defer { try? file.close() }
            var hash = SHA256()
            while true {
                try Task.checkCancellation()
                guard let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
                hash.update(data: chunk)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}
