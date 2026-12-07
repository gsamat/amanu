import CryptoKit
import Darwin
import Foundation

struct VerifiedModelStore: Sendable {
    struct Manifest: Equatable, Sendable { let id: String, fileName: String, revision: String, downloadURL: URL, expectedBytes: Int64, sha256: String }
    struct Progress: Equatable, Sendable {
        let receivedBytes: Int64, totalBytes: Int64?
        var fraction: Double? { totalBytes.flatMap { $0 > 0 ? min(1, max(0, Double(receivedBytes) / Double($0))) : nil } }
    }
    enum Error: Swift.Error, Equatable, CustomStringConvertible {
        case badHTTPStatus(Int), invalidSize(expected: Int64, actual: Int64), invalidSHA256, missingDownloadedFile
        var description: String {
            switch self {
            case .badHTTPStatus(let status): "model download returned HTTP \(status)"
            case .invalidSize(let expected, let actual): "model file is \(actual) bytes; expected \(expected)"
            case .invalidSHA256: "model file's SHA-256 does not match its manifest"
            case .missingDownloadedFile: "model download produced no file"
            }
        }
        var condemnsPartial: Bool {
            switch self {
            case .invalidSize, .invalidSHA256, .badHTTPStatus(416): true
            default: false
            }
        }
    }
    typealias ProgressHandler = @Sendable (Progress) -> Void
    typealias Downloader = @Sendable (_ source: URL, _ partial: URL, _ progress: @escaping ProgressHandler) async throws -> Void
    let directory: URL, manifest: Manifest
    private let downloader: Downloader
    private static var fm: FileManager { .default }
    init(directory: URL, manifest: Manifest, downloader: @escaping Downloader) {
        self.directory = directory
        self.manifest = manifest
        self.downloader = downloader
    }
    var modelURL: URL { directory.appendingPathComponent(manifest.fileName) }
    var partialURL: URL { URL(fileURLWithPath: modelURL.path + ".partial") }
    var lockURL: URL { URL(fileURLWithPath: modelURL.path + ".lock") }
    var bytesOnDisk: Int { Int(Self.size(of: modelURL)) }
    func download(progress: @escaping ProgressHandler = { _ in }) async throws -> URL {
        if try installedModel() != nil { return modelURL }
        return try await SharedDownloads.shared.download(for: modelURL.path) { [self] in try await downloadUnderLock(progress: $0) }.wait(progress: progress)
    }
    func delete() throws { for url in [modelURL, partialURL] where Self.fm.fileExists(atPath: url.path) { try Self.fm.removeItem(at: url) } }
    private func installedModel() throws -> URL? {
        guard Self.fm.fileExists(atPath: modelURL.path) else { return nil }
        do {
            try Self.verify(modelURL, against: manifest)
            return modelURL
        } catch is CancellationError { throw CancellationError() }
        catch {
            try? Self.fm.removeItem(at: modelURL)
            return nil
        }
    }
    private func downloadUnderLock(progress: @escaping ProgressHandler) async throws -> URL {
        try Self.fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let lock = try await FileLock.acquire(lockURL)
        defer { lock.release() }
        if try installedModel() != nil { return modelURL }
        if Self.size(of: partialURL) >= manifest.expectedBytes {
            if (try? install()) != nil { return modelURL }
            try? Self.fm.removeItem(at: partialURL)
        }
        do {
            try await downloader(manifest.downloadURL, partialURL, progress)
            try Task.checkCancellation()
            try install()
            return modelURL
        } catch let error as Error where error.condemnsPartial {
            try? Self.fm.removeItem(at: partialURL)
            throw error
        }
    }
    private func install() throws {
        guard Self.fm.fileExists(atPath: partialURL.path) else { throw Error.missingDownloadedFile }
        do { try Self.verify(partialURL, against: manifest) } catch let error as Error {
            try? Self.fm.removeItem(at: partialURL)
            throw error
        }
        try? Self.fm.removeItem(at: modelURL)
        try Self.fm.moveItem(at: partialURL, to: modelURL)
    }
    fileprivate static func size(of url: URL) -> Int64 { (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0 }
    private static func verify(_ url: URL, against manifest: Manifest) throws {
        let size = (try url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1
        guard size == manifest.expectedBytes else { throw Error.invalidSize(expected: manifest.expectedBytes, actual: size) }
        guard try sha256(of: url) == manifest.sha256.lowercased() else { throw Error.invalidSHA256 }
    }
    private static func sha256(of url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while true {
            try Task.checkCancellation()
            guard let data = try file.read(upToCount: 1_048_576), !data.isEmpty else { break }
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

final class SharedDownloads: @unchecked Sendable {
    static let shared = SharedDownloads()
    private let lock = NSLock()
    private var running: [String: SharedDownload] = [:]
    func download(for key: String, start: @escaping @Sendable (@escaping VerifiedModelStore.ProgressHandler) async throws -> URL) -> SharedDownload {
        lock.withLock {
            if let existing = running[key], existing.reserveWaiter() { return existing }
            let download = SharedDownload(work: start) { [weak self] in self?.forget(key, $0) }
            _ = download.reserveWaiter()
            running[key] = download
            return download
        }
    }
    private func forget(_ key: String, _ download: SharedDownload) { lock.withLock { if running[key] === download { running[key] = nil } } }
}

final class SharedDownload: @unchecked Sendable {
    private struct Waiter { let continuation: CheckedContinuation<URL, Error>, progress: VerifiedModelStore.ProgressHandler }
    private let lock = NSLock()
    private var waiters: [UUID: Waiter] = [:], pendingWaiters = 0, result: Result<URL, Error>?, abandoned = false, task: Task<Void, Never>?
    init(work: @escaping @Sendable (@escaping VerifiedModelStore.ProgressHandler) async throws -> URL, finished: @escaping @Sendable (SharedDownload) -> Void) {
        task = Task.detached(priority: .utility) { [self] in
            let outcome: Result<URL, Error>
            do { outcome = .success(try await work { [self] in report($0) }) } catch { outcome = .failure(error) }
            complete(outcome)
            finished(self)
        }
    }
    var isAbandoned: Bool { lock.withLock { abandoned } }
    fileprivate func reserveWaiter() -> Bool {
        lock.withLock {
            guard !abandoned else { return false }
            pendingWaiters += 1
            return true
        }
    }
    func wait(progress: @escaping VerifiedModelStore.ProgressHandler) async throws -> URL {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let (outcome, cancelTask): (Result<URL, Error>?, Task<Void, Never>?) = lock.withLock {
                    if pendingWaiters > 0 { pendingWaiters -= 1 }
                    if let result { return (result, nil) }
                    if Task.isCancelled { return (.failure(CancellationError()), abandonIfEmpty()) }
                    waiters[id] = Waiter(continuation: continuation, progress: progress)
                    return (nil, nil)
                }
                if let outcome { continuation.resume(with: outcome) }
                cancelTask?.cancel()
            }
        } onCancel: { leave(id) }
    }
    private func leave(_ id: UUID) {
        let (waiter, task) = lock.withLock { (waiters.removeValue(forKey: id), abandonIfEmpty()) }
        waiter?.continuation.resume(throwing: CancellationError())
        task?.cancel()
    }
    private func abandonIfEmpty() -> Task<Void, Never>? {
        guard waiters.isEmpty, pendingWaiters == 0, result == nil else { return nil }
        abandoned = true
        return task
    }
    private func report(_ update: VerifiedModelStore.Progress) { lock.withLock { waiters.values.map(\.progress) }.forEach { $0(update) } }
    private func complete(_ outcome: Result<URL, Error>) {
        lock.withLock { () -> [Waiter] in
            result = outcome
            defer { waiters = [:] }
            return Array(waiters.values)
        }.forEach { $0.continuation.resume(with: outcome) }
    }
}

struct FileLock: Sendable {
    private let descriptor: Int32
    static func acquire(_ url: URL, poll: Duration = .milliseconds(250)) async throws -> FileLock {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path, NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(errno))]) }
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            do {
                guard errno == EWOULDBLOCK || errno == EINTR else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                try await Task.sleep(for: poll)
            } catch {
                close(descriptor)
                throw error
            }
        }
        return FileLock(descriptor: descriptor)
    }
    func release() {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

enum ModelDownloader {
    static func download(source: URL, partial: URL, progress: @escaping VerifiedModelStore.ProgressHandler, configuration: URLSessionConfiguration = .ephemeral) async throws {
        let existing = VerifiedModelStore.size(of: partial), delegate = Delegate(partial: partial, offset: existing, progress: progress), queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: source)
        if existing > 0 { request.setValue("bytes=\(existing)-", forHTTPHeaderField: "Range") }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { delegate.start(session.dataTask(with: request), continuation: $0) }
        } onCancel: { delegate.cancel() }
    }
    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let partial: URL, offset: Int64, progress: VerifiedModelStore.ProgressHandler, lock = NSLock()
        private var file: FileHandle?, continuation: CheckedContinuation<Void, Swift.Error>?, task: URLSessionTask?
        private var received: Int64 = 0, expected: Int64?, finished = false, cancelled = false
        init(partial: URL, offset: Int64, progress: @escaping VerifiedModelStore.ProgressHandler) {
            self.partial = partial
            self.offset = offset
            self.progress = progress
        }
        func start(_ task: URLSessionTask, continuation: CheckedContinuation<Void, Swift.Error>) {
            lock.withLock {
                self.continuation = continuation
                self.task = task
                if finished || cancelled { task.cancel() }
            }
            task.resume()
        }
        func cancel() {
            lock.withLock {
                cancelled = true
                task?.cancel()
            }
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            do {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 200
                guard (200..<300).contains(status) else { throw VerifiedModelStore.Error.badHTTPStatus(status) }
                let resuming = status == 206 && offset > 0
                if !FileManager.default.fileExists(atPath: partial.path) || !resuming { FileManager.default.createFile(atPath: partial.path, contents: nil) }
                let handle = try FileHandle(forWritingTo: partial)
                if resuming { try handle.seekToEnd() } else { try handle.truncate(atOffset: 0) }
                received = resuming ? offset : 0
                expected = response.expectedContentLength > 0 ? received + response.expectedContentLength : nil
                lock.withLock { file = handle }
                completionHandler(.allow)
            } catch {
                completionHandler(.cancel)
                complete(.failure(error))
            }
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            do {
                try lock.withLock { file }?.write(contentsOf: data)
                received += Int64(data.count)
                progress(.init(receivedBytes: received, totalBytes: expected))
            } catch {
                dataTask.cancel()
                complete(.failure(error))
            }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Swift.Error?) {
            complete(error.map { .failure(lock.withLock { cancelled } ? CancellationError() : $0) } ?? .success(()))
        }
        private func complete(_ result: Result<Void, Swift.Error>) {
            lock.withLock { () -> CheckedContinuation<Void, Swift.Error>? in
                guard !finished else { return nil }
                finished = true
                try? file?.close()
                file = nil
                defer { continuation = nil }
                return continuation
            }?.resume(with: result)
        }
    }
}
