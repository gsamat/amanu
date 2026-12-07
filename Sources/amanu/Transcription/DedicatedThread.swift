import Foundation

enum DedicatedThread {
    static func run<T: Sendable>(_ name: String, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            let thread = Thread { continuation.resume(with: Result { try work() }) }
            thread.name = "amanu \(name)"
            thread.qualityOfService = .userInitiated
            thread.stackSize = 8 << 20
            thread.start()
        }
    }
}
