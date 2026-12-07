import Foundation

struct ImportQueue {
    private var waiting: [URL] = []
    private(set) var isRunning = false
    private var stopping = false
    private var closed = false

    mutating func add(_ files: [URL]) -> Bool {
        guard !closed, !files.isEmpty else { return false }
        waiting.append(contentsOf: files)
        guard !isRunning else { return false }
        isRunning = true
        stopping = false
        return true
    }

    mutating func nextBatch() -> [URL]? {
        guard isRunning, !stopping, !waiting.isEmpty else { return nil }
        defer { waiting.removeAll(keepingCapacity: true) }
        return waiting
    }

    mutating func cancel() {
        waiting.removeAll(keepingCapacity: true)
        if isRunning { stopping = true }
    }

    mutating func close() {
        cancel()
        closed = true
    }

    mutating func runEnded() -> Bool {
        isRunning = false
        stopping = false
        guard !closed, !waiting.isEmpty else { return false }
        isRunning = true
        return true
    }
}
