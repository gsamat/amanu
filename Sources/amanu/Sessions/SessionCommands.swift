import ArgumentParser
import Foundation

/// `amanu sessions` — what has been recorded and what is still owed on it.
struct Sessions: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sessions",
        abstract: "List recordings and what still needs doing to them."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    @Flag(name: .long, help: "Only sessions with work outstanding.")
    var pending = false

    func run() throws {
        let root = Config.resolveRoot(cliOverride: out)
        _ = MainActor.assumeIsolated {
            RecordingSession.recoverInterrupted(root: root)
        }
        let items = SessionInventory.scan(root: root)
            .filter { !pending || $0.isOutstanding }

        guard !items.isEmpty else {
            print(pending ? "Nothing outstanding." : "No recordings in \(root.path).")
            return
        }
        for item in items {
            print(item.summaryLine)
            print("    \(item.dir.path)")
            print("")
        }
        let outstanding = items.count { $0.isOutstanding }
        print("\(items.count) session(s), \(outstanding) with work outstanding.")
    }
}

/// `amanu search` — find meetings by title, speaker name, summary, or transcript.
struct SearchSessions: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Search across meeting titles, speaker names, summaries, and transcripts."
    )

    @Argument(help: "Words to search for. Optional when filtering by --speaker or --since.")
    var query: String?

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    @Option(name: .long, help: "Limit search to one artifact: all, summary, or transcript.")
    var `in`: String = "all"

    @Option(name: .long, help: "Only sessions where this speaker appears (and their lines in transcripts).")
    var speaker: String?

    @Option(name: .long, help: "Only sessions on or after this date (YYYY-MM-DD) or window (e.g. 24h, 7d, 2w, 1mo).")
    var since: String?

    @Option(name: .long, help: "Maximum matching excerpts shown per session.")
    var maxHits: Int = 3

    @Flag(name: .long, help: "Emit machine-readable JSON.")
    var json = false

    func run() throws {
        guard let scope = SessionSearch.Scope(rawValue: `in`.lowercased()) else {
            throw ValidationError("unknown --in scope '\(`in`)'; expected all, summary, or transcript.")
        }
        let sinceDate: Date?
        if let since {
            guard let parsed = SessionSearch.parseSince(since) else {
                throw ValidationError("could not parse --since '\(since)'; use YYYY-MM-DD or a window like 7d, 2w, or 24h.")
            }
            sinceDate = parsed
        } else {
            sinceDate = nil
        }

        let searchQuery = SessionSearch.Query(
            text: query ?? "",
            scope: scope,
            speaker: speaker,
            since: sinceDate,
            maxHitsPerSession: max(1, maxHits)
        )
        guard !searchQuery.isEmpty else {
            throw ValidationError("provide a search query, --speaker, or --since.")
        }

        let root = Config.resolveRoot(cliOverride: out)
        let matches = SessionSearch.search(root: root, query: searchQuery)

        if json {
            print(try SessionSearch.encodeJSON(matches))
            return
        }

        guard !matches.isEmpty else {
            print("No matching recordings in \(root.path).")
            return
        }
        for match in matches {
            print(Self.formatMatch(match))
            print("")
        }
        print("\(matches.count) matching session(s).")
    }

    static func formatMatch(_ match: SessionSearch.Match) -> String {
        let item = match.item
        let when = item.started.map { SessionInventory.Item.stamp.string(from: $0) } ?? item.name
        let length = item.duration.map { " \(Int($0 / 60))m" } ?? ""
        let title = item.title.map { " \($0)" } ?? ""
        var lines = ["\(when)\(length)\(title)", "    \(item.dir.path)"]
        for hit in match.hits {
            var prefix = "[\(hit.field.rawValue)"
            if let ms = hit.timestampMs { prefix += " \(SessionSearch.formatTimestamp(ms))" }
            if let speaker = hit.speaker, hit.field == .transcript { prefix += " · \(speaker)" }
            prefix += "]"
            lines.append("    \(prefix) \(hit.snippet)")
        }
        return lines.joined(separator: "\n")
    }
}

/// Rebuild diarized Markdown from the canonical JSON without transcribing again.
struct FormatTranscripts: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "format-transcripts",
        abstract: "Rebuild AssemblyAI and ElevenLabs transcript.md in existing recording folders."
    )

    @Option(name: .long, help: "Recordings root directory (overrides the config file).")
    var out: String?

    @Flag(name: .long, help: "Show which files would change without writing them.")
    var dryRun = false

    func run() throws {
        var failures: [(URL, Error)] = []
        let changed = try Self.reformat(
            in: Config.resolveRoot(cliOverride: out), dryRun: dryRun,
            onFailure: { failures.append(($0, $1)) })
        for dir in changed { print(dir.appendingPathComponent("transcript.md").path) }
        print("\(changed.count) transcript(s) \(dryRun ? "would be reformatted" : "reformatted").")
        guard !failures.isEmpty else { return }
        for (dir, error) in failures {
            SessionLog.complain("skipped \(dir.path): \(error)")
        }
        SessionLog.complain("\(failures.count) session(s) could not be reformatted.")
        throw ExitCode(1)
    }

    /// Rewrite every AssemblyAI `transcript.md` under `root` that differs from
    /// what its `transcript.json` renders to, and return the folders changed.
    ///
    /// One session that cannot be read is reported through `onFailure` and
    /// passed over rather than ending the run: the command exists for a
    /// recordings folder with years in it, and a single damaged transcript
    /// used to leave every session after it alphabetically untouched. Only a
    /// root that cannot be listed at all throws.
    static func reformat(
        in root: URL,
        dryRun: Bool = false,
        onFailure: (URL, Error) -> Void = { _, _ in }
    ) throws -> [URL] {
        let fileManager = FileManager.default
        let folders = try fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        var changed: [URL] = []
        for dir in folders {
            do {
                guard try dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                else { continue }
                let jsonURL = dir.appendingPathComponent("transcript.json")
                guard fileManager.fileExists(atPath: jsonURL.path) else { continue }
                let transcript = try JSONDecoder().decode(
                    Transcript.self, from: Data(contentsOf: jsonURL))
                guard Transcript.formatsTurns(transcript.engine) else { continue }
                let markdownURL = dir.appendingPathComponent("transcript.md")
                let rendered = Data(transcript.rendered(
                    title: dir.lastPathComponent, names: SpeakerNames.read(from: dir)).utf8)
                if (try? Data(contentsOf: markdownURL)) == rendered { continue }
                if !dryRun {
                    try rendered.write(to: markdownURL, options: .atomic)
                }
                changed.append(dir)
            } catch {
                onFailure(dir, error)
            }
        }
        return changed
    }
}

/// `amanu process <folder>` — finish one session, wherever it lives now.
///
/// Takes an arbitrary path rather than a session name on purpose. The folder
/// in question may have been moved out of the recordings root entirely, and it
/// is still a complete session: the audio to transcribe, and everything needed
/// to name its speakers and summarize it, is inside it. Sessions recorded
/// before 2026.08.18 still carry a `Finish processing.command` that calls this
/// with their own location, which is another reason it takes a path.
///
/// Named `ProcessSession` rather than `Process` because the latter is
/// `Foundation.Process`: a command type shadowing it breaks every subprocess
/// in the program, including the CLI model backends this command depends on.
struct ProcessSession: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "process",
        abstract: "Finish a recording: speaker names, summary, or a missing transcript."
    )

    @Argument(help: "The session folder. Defaults to the current directory.")
    var folder: String?

    @Flag(
        name: .long,
        help: "Transcribe again from the audio, discarding the transcript, names and summary."
    )
    var again = false

    func run() throws {
        let dir = URL(
            fileURLWithPath: (folder ?? FileManager.default.currentDirectoryPath as String)
                .expandingTilde,
            isDirectory: true
        ).standardizedFileURL

        let item = try Self.prepare(dir)
        Analytics.start(surface: .cli)
        defer { Analytics.flushOnExit() }
        print(item.summaryLine)

        switch PostProcessor.plan(for: item, again: again) {
        case .refuse(let why):
            print("")
            print(why)
            throw ExitCode(1)

        case .transcribe(let clearingFirst):
            if clearingFirst {
                guard PostProcessor.markForRetranscription(dir) else {
                    print("")
                    if let holder = SessionClaim.holder(dir), holder.isAlive {
                        print(SessionClaim.Busy(session: dir.lastPathComponent, holder: holder))
                    } else {
                        print("Couldn't mark \(dir.lastPathComponent) for re-transcription.")
                    }
                    throw ExitCode(1)
                }
            }
            print("")
            print("Transcribing from the audio — this takes a while, and prints nothing "
                + "until it's done.")
            do {
                // The same coordinator the app runs, with a queue of one. On a
                // settled session it pulls the microphone and the far end back
                // out of audio.m4a a channel at a time; on one that never got
                // that far it reads the tracks as they were recorded.
                try runBlocking { try await TranscriptionCoordinator().transcribeNow(dir) }
            } catch let busy as SessionClaim.Busy {
                // The running app got to this folder first. Nothing has been
                // touched, and there is nothing to fix — so this reads as a
                // refusal rather than as a failure, and points at the copy of
                // amanu that is doing the work.
                print("")
                print(busy)
                throw ExitCode(1)
            } catch {
                print("")
                print("Transcription failed: \(error)")
                print(Self.logHint(dir))
                throw ExitCode(1)
            }

        case .finish:
            // Somebody typed this about this folder, so what gave up is tried
            // again: they may well have just fixed the reason it did.
            let work = try runBlocking {
                await PostProcessor.finish(dir, retryingFailed: true)
            }
            StopHook.fireIfOwed(dir)
            if work.isEmpty {
                // Nothing done has two meanings and only one of them is good
                // news. A session the app is naming and summarizing right now
                // must not be reported as finished.
                if let holder = SessionClaim.holder(dir), holder.isAlive {
                    print("")
                    print(SessionClaim.Busy(session: dir.lastPathComponent, holder: holder))
                    throw ExitCode(1)
                }
                print("\nNothing to do — everything that can be done is done.")
                return
            }
        }

        print("")
        if let refreshed = SessionInventory.item(for: dir) {
            print(refreshed.summaryLine)
        }
        print("\n" + Self.logHint(dir))
    }

    static func prepare(_ dir: URL) throws -> SessionInventory.Item {
        _ = MainActor.assumeIsolated {
            RecordingSession.recoverInterrupted(root: dir.deletingLastPathComponent())
        }
        guard FileManager.default.fileExists(
            atPath: dir.appendingPathComponent("meta.json").path
        ) else {
            throw ValidationError(
                "\(dir.path) doesn't look like a recording — no meta.json in it."
            )
        }
        guard let item = SessionInventory.item(for: dir) else {
            throw ValidationError("couldn't read \(dir.path)/meta.json.")
        }
        return item
    }

    private static func logHint(_ dir: URL) -> String {
        "See \(dir.appendingPathComponent("transcribe.log").lastPathComponent) for detail."
    }
}

/// ArgumentParser's `run()` is synchronous, and these commands are one-shot
/// processes whose whole purpose is the async work — so waiting for it is
/// the entire job rather than a blocked main thread.
func runBlocking<T: Sendable>(
    _ work: @escaping @Sendable () async throws -> T
) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    nonisolated(unsafe) var result: Result<T, Error>?
    Task {
        do {
            result = .success(try await work())
        } catch {
            result = .failure(error)
        }
        semaphore.signal()
    }
    semaphore.wait()
    return try result!.get()
}

extension String {
    var expandingTilde: String { Home.current.expanding(self).path }
}
