import Darwin
import Foundation

enum SessionLock {
    @TaskLocal private static var held: Set<String> = []

    static func withLock<T>(_ dir: URL, _ body: () throws -> T) rethrows -> T {
        let key = dir.standardizedFileURL.resolvingSymlinksInPath().path
        if held.contains(key) { return try body() }

        let descriptor = open(dir.path, O_RDONLY)
        var locked = false
        while descriptor >= 0 {
            if flock(descriptor, LOCK_EX) == 0 {
                locked = true
                break
            }
            if errno != EINTR { break }
        }
        defer {
            if locked { flock(descriptor, LOCK_UN) }
            if descriptor >= 0 { close(descriptor) }
        }
        return try $held.withValue(held.union([key])) { try body() }
    }
}
