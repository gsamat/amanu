import ArgumentParser
import Foundation

struct Sessions: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "sessions", abstract: "List recordings and what still needs doing to them.")
    @Option(name: .long, help: "Recordings root directory (overrides the config file).") var out: String?
    @Flag(name: .long, help: "Only sessions with work outstanding.") var pending = false
    func run() throws {
        let root = Config.resolveRoot(cliOverride: out)
        _ = MainActor.assumeIsolated { RecordingSession.recoverInterrupted(root: root) }
        let items = SessionInventory.scan(root: root).filter { !pending || $0.isOutstanding }
        if items.isEmpty {
            print(pending ? "Nothing outstanding." : "No recordings in \(root.path).")
        } else {
            for item in items { print("\(item.summaryLine)\n    \(item.dir.path)\n") }
            print("\(items.count) session(s), \(items.count { $0.isOutstanding }) with work outstanding.")
        }
    }
}

struct FormatTranscripts: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "format-transcripts", abstract: "Rebuild AssemblyAI and ElevenLabs transcript.md in existing recording folders.")
    @Option(name: .long, help: "Recordings root directory (overrides the config file).") var out: String?
    @Flag(name: .long, help: "Show which files would change without writing them.") var dryRun = false
    func run() throws {
        var failures: [(URL, Error)] = []
        let changed = try Self.reformat(in: Config.resolveRoot(cliOverride: out), dryRun: dryRun) { failures.append(($0, $1)) }
        for dir in changed { print(dir.appendingPathComponent("transcript.md").path) }
        print("\(changed.count) transcript(s) \(dryRun ? "would be reformatted" : "reformatted").")
        guard !failures.isEmpty else { return }
        for (dir, error) in failures { SessionLog.complain("skipped \(dir.path): \(error)") }
        SessionLog.complain("\(failures.count) session(s) could not be reformatted.")
        throw ExitCode(1)
    }
    static func reformat(in root: URL, dryRun: Bool = false, onFailure: (URL, Error) -> Void = { _, _ in }) throws -> [URL] {
        let fm = FileManager.default
        var changed: [URL] = []
        for dir in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            do {
                let jsonURL = dir.appendingPathComponent("transcript.json")
                guard try dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true, fm.fileExists(atPath: jsonURL.path) else { continue }
                let transcript = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: jsonURL))
                guard Transcript.formatsTurns(transcript.engine) else { continue }
                let markdownURL = dir.appendingPathComponent("transcript.md")
                let rendered = Data(transcript.rendered(title: dir.lastPathComponent, names: SpeakerNames.read(from: dir)).utf8)
                guard (try? Data(contentsOf: markdownURL)) != rendered else { continue }
                if !dryRun { try rendered.write(to: markdownURL, options: .atomic) }
                changed.append(dir)
            } catch { onFailure(dir, error) }
        }
        return changed
    }
}

struct ProcessSession: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "process", abstract: "Finish a recording: speaker names, summary, or a missing transcript.")
    @Argument(help: "The session folder. Defaults to the current directory.") var folder: String?
    @Flag(name: .long, help: "Transcribe again from the audio, discarding the transcript, names and summary.") var again = false
    func run() throws {
        let dir = URL(fileURLWithPath: (folder ?? FileManager.default.currentDirectoryPath).expandingTilde, isDirectory: true).standardizedFileURL
        let item = try Self.prepare(dir), logHint = "See transcribe.log for detail."
        Analytics.start(surface: .cli)
        defer { Analytics.flushOnExit() }
        print(item.summaryLine)
        switch PostProcessor.plan(for: item, again: again) {
        case .refuse(let why):
            print("\n\(why)")
            throw ExitCode(1)
        case .transcribe(let clearingFirst):
            if clearingFirst, !PostProcessor.markForRetranscription(dir) {
                let busy = SessionClaim.holder(dir).flatMap { $0.isAlive ? SessionClaim.Busy(session: dir.lastPathComponent, holder: $0) : nil }
                print(busy.map { "\n\($0)" } ?? "\nCouldn't mark \(dir.lastPathComponent) for re-transcription.")
                throw ExitCode(1)
            }
            print("\nTranscribing from the audio — this takes a while, and prints nothing until it's done.")
            do {
                try runBlocking { try await TranscriptionCoordinator().transcribeNow(dir) }
            } catch let busy as SessionClaim.Busy {
                print("\n\(busy)")
                throw ExitCode(1)
            } catch {
                print("\nTranscription failed: \(error)")
                print(logHint)
                throw ExitCode(1)
            }
        case .finish:
            let work = try runBlocking { await PostProcessor.finish(dir, retryingFailed: true) }
            StopHook.fireIfOwed(dir)
            if work.isEmpty {
                if let holder = SessionClaim.holder(dir), holder.isAlive {
                    print("\n\(SessionClaim.Busy(session: dir.lastPathComponent, holder: holder))")
                    throw ExitCode(1)
                }
                print("\nNothing to do — everything that can be done is done.")
                return
            }
        }
        print("")
        if let refreshed = SessionInventory.item(for: dir) { print(refreshed.summaryLine) }
        print("\n" + logHint)
    }
    static func prepare(_ dir: URL) throws -> SessionInventory.Item {
        _ = MainActor.assumeIsolated { RecordingSession.recoverInterrupted(root: dir.deletingLastPathComponent()) }
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent("meta.json").path) else { throw ValidationError("\(dir.path) doesn't look like a recording — no meta.json in it.") }
        guard let item = SessionInventory.item(for: dir) else { throw ValidationError("couldn't read \(dir.path)/meta.json.") }
        return item
    }
}

func runBlocking<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var result: Result<T, Error>?
    Task {
        do { result = .success(try await work()) } catch { result = .failure(error) }
        semaphore.signal()
    }
    semaphore.wait()
    return try result!.get()
}

extension String { var expandingTilde: String { Home.current.expanding(self).path } }
