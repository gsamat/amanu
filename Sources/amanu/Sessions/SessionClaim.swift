import Foundation

enum SessionClaim {
    static let file = ".transcribing.json"
    static let unreadableGrace: TimeInterval = 60
    enum Stage: String { case transcribe, finish }
    enum State { case absent, held(Holder), unreadable(since: Date?) }
    struct Holder {
        let pid: Int32, started: Date?, stage: String
        var isAlive: Bool { RecordingSession.processIsAlive(pid) }
    }
    struct Busy: Error, CustomStringConvertible {
        let session: String, holder: Holder?
        var description: String {
            guard let holder else { return "Something else is already working on this recording: its \(SessionClaim.file) can't be read, so amanu is leaving the folder alone. Delete that file if no other copy of amanu is running." }
            let what = holder.stage == Stage.finish.rawValue ? "naming and summarizing this recording" : "transcribing this recording"
            return holder.pid == ProcessInfo.processInfo.processIdentifier
                ? "This copy of amanu is already \(what) — leaving it to the run that has it."
                : "Another amanu (pid \(holder.pid)) is already \(what). Let it finish, or quit it and run this again."
        }
        var described: String {
            guard let holder else { return localised("Something else is already working on this recording: its \(SessionClaim.file) can't be read, so amanu is leaving it alone.", "Этой записью уже кто-то занят: её \(SessionClaim.file) не читается, поэтому amanu её не трогает.") }
            return switch (holder.pid == ProcessInfo.processInfo.processIdentifier, holder.stage == Stage.finish.rawValue) {
            case (true, true): localised("amanu is naming and summarizing this recording right now.", "amanu прямо сейчас подбирает имена и пишет саммари для этой записи.")
            case (true, false): localised("amanu is transcribing this recording right now.", "amanu прямо сейчас расшифровывает эту запись.")
            case (false, true): localised("Another amanu (pid \(holder.pid)) is naming and summarizing this recording. Let it finish, then try again.", "Другая amanu (pid \(holder.pid)) подбирает имена и пишет саммари для этой записи. Дайте ей закончить и попробуйте снова.")
            case (false, false): localised("Another amanu (pid \(holder.pid)) is transcribing this recording. Let it finish, then try again.", "Другая amanu (pid \(holder.pid)) расшифровывает эту запись. Дайте ей закончить и попробуйте снова.")
            }
        }
    }
    static func state(_ dir: URL) -> State {
        let path = url(dir).path
        guard FileManager.default.fileExists(atPath: path) else { return .absent }
        return holder(dir).map(State.held) ?? .unreadable(since: (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date)
    }
    private static func isFresh(_ since: Date?, now: Date = Date()) -> Bool { since.map { now.timeIntervalSince($0) < unreadableGrace } ?? true }
    static func isHeld(_ dir: URL) -> Bool {
        switch state(dir) {
        case .absent: false
        case .held(let holder): holder.isAlive
        case .unreadable(let since): isFresh(since)
        }
    }
    static func holder(_ dir: URL) -> Holder? {
        guard let data = try? Data(contentsOf: url(dir)), let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let pid = json["pid"] as? Int32 else { return nil }
        return Holder(pid: pid, started: (json["started"] as? String).flatMap { ISO8601DateFormatter().date(from: $0) }, stage: json["stage"] as? String ?? Stage.transcribe.rawValue)
    }
    static func acquire(_ dir: URL, stage: Stage) throws {
        if try create(url(dir), stage: stage) { return }
        try SessionLock.withLock(dir) {
            switch state(dir) {
            case .absent: guard try create(url(dir), stage: stage) else { throw Busy(session: dir.lastPathComponent, holder: holder(dir)) }
            case .held(let holder) where holder.isAlive: throw Busy(session: dir.lastPathComponent, holder: holder)
            case .held(let holder):
                try replace(url(dir), stage: stage)
                appendSessionLog("reclaiming \(file) from pid \(holder.pid), which is no longer running", to: dir)
            case .unreadable(let since) where isFresh(since): throw Busy(session: dir.lastPathComponent, holder: nil)
            case .unreadable:
                try replace(url(dir), stage: stage)
                appendSessionLog("reclaiming \(file), which could not be read and has not changed in over a minute", to: dir)
            }
        }
    }
    static func release(_ dir: URL) {
        SessionLock.withLock(dir) {
            if holder(dir)?.pid == ProcessInfo.processInfo.processIdentifier { try? FileManager.default.removeItem(at: url(dir)) }
        }
    }
    static func url(_ dir: URL) -> URL { dir.appendingPathComponent(file) }
    static func create(_ url: URL, stage: Stage, write: (FileHandle, Data) throws -> Void = { try $0.write(contentsOf: $1) }) throws -> Bool {
        let staged = try writeStaged(url, stage: stage, write: write)
        defer { unlink(staged.path) }
        if link(staged.path, url.path) == 0 { return true }
        if errno == EEXIST { return false }
        throw ClaimError.cannotWrite(url, String(cString: strerror(errno)))
    }
    private static func replace(_ url: URL, stage: Stage) throws {
        let staged = try writeStaged(url, stage: stage) { try $0.write(contentsOf: $1) }
        guard rename(staged.path, url.path) == 0 else {
            let why = String(cString: strerror(errno))
            unlink(staged.path)
            throw ClaimError.cannotWrite(url, why)
        }
    }
    private static func writeStaged(_ url: URL, stage: Stage, write: (FileHandle, Data) throws -> Void) throws -> URL {
        let staged = url.deletingLastPathComponent().appendingPathComponent("\(file).\(UUID().uuidString).tmp")
        let descriptor = open(staged.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard descriptor >= 0 else { throw ClaimError.cannotWrite(url, String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try write(handle, try JSONSerialization.data(withJSONObject: ["pid": ProcessInfo.processInfo.processIdentifier, "started": ISO8601DateFormatter().string(from: Date()), "stage": stage.rawValue], options: [.prettyPrinted, .sortedKeys]))
            try handle.close()
        } catch {
            try? handle.close()
            unlink(staged.path)
            throw ClaimError.cannotWrite(url, "\(error)")
        }
        return staged
    }
    enum ClaimError: Error, CustomStringConvertible {
        case cannotWrite(URL, String)
        var description: String { switch self { case .cannotWrite(let url, let why): "can't write \(url.path): \(why)" } }
    }
}
