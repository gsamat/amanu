import Darwin
import Foundation
import os.lock

enum Subprocess {
    struct Output: Sendable { let status: Int32, stdout: Data, stderr: Data }
    enum Failure: Error { case outputTooLarge }

    static func run(executable: String, arguments: [String], input: Data, timeout: TimeInterval) async throws -> Output {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try runSync(executable: executable, arguments: arguments, input: input, timeout: timeout, isCancelled: { cancelled.withLock { $0 } }) })
                }
            }
        } onCancel: { cancelled.withLock { $0 = true } }
    }

    static func runSync(executable: String, arguments: [String], input: Data = Data(), timeout: TimeInterval, isCancelled: @Sendable () -> Bool = { false }) throws -> Output {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("amanu-process-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        func anonymousFile(_ name: String) throws -> FileHandle {
            let path = scratch.appendingPathComponent(name).path
            let fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            guard unlink(path) == 0 else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                try? handle.close()
                throw error
            }
            return handle
        }
        let stdin = try anonymousFile("stdin"), stdout = try anonymousFile("stdout"), stderr = try anonymousFile("stderr")
        defer { [stdin, stdout, stderr].forEach { try? $0.close() } }
        try stdin.write(contentsOf: input)
        try stdin.seek(toOffset: 0)
        if isCancelled() { throw CancellationError() }
        let process = Process(), executableURL = URL(fileURLWithPath: executable)
        process.executableURL = executableURL
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = [executableURL.deletingLastPathComponent().path, environment["PATH"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ":")
        process.environment = environment
        process.currentDirectoryURL = scratch
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout), maxOutput: Int64 = 32 * 1024 * 1024
        func stopAndThrow(_ error: Error) throws -> Never {
            if process.isRunning {
                process.terminate()
                if done.wait(timeout: .now() + 0.25) == .timedOut, process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
            }
            throw error
        }
        func size(_ handle: FileHandle) -> Int64 {
            var info = stat()
            return fstat(handle.fileDescriptor, &info) == 0 ? Int64(info.st_size) : 0
        }
        while done.wait(timeout: .now() + 0.02) == .timedOut {
            if isCancelled() { try stopAndThrow(CancellationError()) }
            if ProcessInfo.processInfo.systemUptime >= deadline { try stopAndThrow(URLError(.timedOut)) }
            if size(stdout) + size(stderr) > maxOutput { try stopAndThrow(Failure.outputTooLarge) }
        }
        if isCancelled() { throw CancellationError() }
        guard size(stdout) + size(stderr) <= maxOutput else { throw Failure.outputTooLarge }
        try stdout.seek(toOffset: 0)
        try stderr.seek(toOffset: 0)
        return Output(status: process.terminationStatus, stdout: try stdout.readToEnd() ?? Data(), stderr: try stderr.readToEnd() ?? Data())
    }
}
