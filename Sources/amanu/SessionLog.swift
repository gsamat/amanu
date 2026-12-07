import Foundation

func appendSessionLog(_ message: String, to dir: URL) {
    let line = Data("\(ISO8601DateFormatter().string(from: Date())) \(message)\n".utf8)
    let url = dir.appendingPathComponent("transcribe.log")
    let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
    guard descriptor >= 0 else {
        SessionLog.complain("couldn't open \(url.path): \(String(cString: strerror(errno)))")
        return
    }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    defer { try? handle.close() }
    do {
        try SessionLog.append(line, to: handle)
    } catch {
        SessionLog.complain("couldn't write \(url.path): \(error)")
    }
}

enum SessionLog {
    static func append(_ line: Data, to handle: FileHandle) throws {
        try handle.write(contentsOf: line)
    }

    static func complain(_ message: String) {
        fputs("amanu: \(message)\n", stderr)
    }
}
