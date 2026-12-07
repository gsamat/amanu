import ArgumentParser
import Foundation

struct TranscribeFile: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "transcribe", abstract: "Transcribe audio or video files amanu did not record.")
    @Argument(help: "The audio or video files to transcribe.") var files: [String]
    @Option(name: .long, help: "What to write: txt, srt or vtt. Repeat the flag for more than one.") var format: [TranscriptText.Format] = [.txt]
    @Option(name: .long, help: "Write the text here instead of beside each file.") var outputDir: String?
    @Flag(name: .customLong("stdout"), help: "Print the transcript instead of writing it to a file.") var toStandardOutput = false
    @Flag(name: .long, help: "Also name the speakers and write a summary, as for a meeting.") var summary = false
    @Flag(name: .long, help: "Save the imported session into the Recordings meetings folder instead of the CLI cache.") var saveToRecordings = false
    private var sources: [URL] { files.map { URL(fileURLWithPath: $0.expandingTilde).standardizedFileURL } }

    func validate() throws {
        if files.isEmpty { throw ValidationError("specify at least one audio or video file to transcribe.") }
        if toStandardOutput, outputDir != nil { throw ValidationError("--stdout prints the transcript; there is nowhere for --output-dir to put it.") }
        if toStandardOutput, Set(format).count > 1 || files.count > 1 { throw ValidationError("--stdout prints one transcript in one format; pick one file and one format.") }
        for source in sources {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory) else { throw ValidationError("there is no file at \(source.path).") }
            if isDirectory.boolValue { throw ValidationError("\(source.path) is a folder — name the files in it, for instance `amanu transcribe \(source.path)/*.m4a`.") }
        }
        if !toStandardOutput {
            let targetDir = outputDir.map { URL(fileURLWithPath: $0.expandingTilde, isDirectory: true).standardizedFileURL }
            let destinations = sources.map { Self.destination(for: $0, format: format.first ?? .txt, in: targetDir).path }
            if let repeated = Dictionary(grouping: destinations, by: { $0 }).first(where: { $0.value.count > 1 }) {
                throw ValidationError("more than one input would write to \(repeated.key); rename a file or transcribe them separately.")
            }
        }
    }

    func run() throws {
        let directory: URL? = try outputDir.map {
            let dir = URL(fileURLWithPath: $0.expandingTilde, isDirectory: true).standardizedFileURL
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        }
        let formats = Set(format).sorted { $0.rawValue < $1.rawValue }, sources = sources, toStandardOutput = toStandardOutput
        let sessionRoot = saveToRecordings ? Config.resolveRoot(cliOverride: nil) : Home.current.cliTranscriptions
        let coordinator = saveToRecordings ? TranscriptionCoordinator() : TranscriptionCoordinator(onStop: { nil })
        Analytics.start(surface: .cli)
        defer { Analytics.flushOnExit() }
        let transcriber = FileTranscriber(importer: MediaImportCoordinator(root: sessionRoot, removingStaleStaging: false), transcription: coordinator, summary: summary, report: Self.say)
        let failed = try runBlocking {
            var failed: [String] = []
            for source in sources {
                do {
                    let result = try await transcriber.transcribe(source, keepEngineWarm: sources.count > 1)
                    for format in formats {
                        let text = TranscriptText.render(result.transcript, as: format, names: result.names)
                        if toStandardOutput {
                            print(text, terminator: "")
                        } else {
                            let written = Self.destination(for: source, format: format, in: directory)
                            try Data(text.utf8).write(to: written, options: .atomic)
                            print(written.path)
                        }
                    }
                } catch {
                    failed.append(source.lastPathComponent)
                    Self.say("\(source.lastPathComponent): \(error)")
                }
            }
            await transcriber.release()
            return failed
        }
        if sources.count > 1 {
            let tally = "transcribed \(sources.count - failed.count) of \(sources.count) files"
            Self.say(failed.isEmpty ? tally : tally + ", failed: " + failed.joined(separator: ", "))
        }
        if !failed.isEmpty { throw ExitCode(1) }
    }

    static func destination(for source: URL, format: TranscriptText.Format, in directory: URL?) -> URL {
        (directory ?? source.deletingLastPathComponent()).appendingPathComponent(source.deletingPathExtension().lastPathComponent).appendingPathExtension(format.rawValue)
    }
    private static func say(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }
}

extension TranscriptText.Format: ExpressibleByArgument {}

struct FileTranscriber: Sendable {
    struct Result: Sendable { let session: URL, transcript: Transcript, names: SpeakerNames? }
    struct Refused: Error, CustomStringConvertible { let description: String }
    let importer: MediaImportCoordinator, transcription: TranscriptionCoordinator, summary: Bool
    var transcriptionEnabled: Bool = Config.transcriptionEnabled()
    let report: @Sendable (String) -> Void

    func transcribe(_ source: URL, keepEngineWarm: Bool = false) async throws -> Result {
        guard transcriptionEnabled else { throw Refused(description: "\(PostProcessor.Refusal.transcriptionOff)") }
        let session = try await session(for: source)
        guard let item = SessionInventory.item(for: session) else { throw Refused(description: "couldn't read \(session.path)/meta.json.") }
        switch PostProcessor.plan(for: item, transcriptionEnabled: transcriptionEnabled) {
        case .refuse(let why): throw Refused(description: "\(why)\nThe session is \(session.path).")
        case .transcribe:
            report("transcribing \(source.lastPathComponent) — this takes a while, and prints nothing until it's done")
            do { try await transcription.transcribeNow(session, releaseWhenDone: !keepEngineWarm) }
            catch let busy as SessionClaim.Busy { throw Refused(description: "\(busy)") }
            catch { throw Refused(description: "transcription failed: \(error)\nSee \(session.appendingPathComponent("transcribe.log").path) for detail.") }
        case .finish:
            report("\(source.lastPathComponent) was transcribed before — reusing \(session.lastPathComponent)")
            await PostProcessor.finish(session)
        }
        guard let transcript = PostProcessor.readTranscript(session) else {
            throw Refused(description: "nothing was transcribed for \(source.lastPathComponent) — see \(session.path).")
        }
        let summaryFile = session.appendingPathComponent("summary.md")
        if summary, FileManager.default.fileExists(atPath: summaryFile.path) { report("summary: \(summaryFile.path)") }
        return Result(session: session, transcript: transcript, names: SpeakerNames.read(from: session))
    }

    func release() async { await transcription.releaseEngine() }

    private func session(for source: URL) async throws -> URL {
        let result = await importer.importFiles([source])
        if let failure = result.failures.first { throw Refused(description: failure.message) }
        guard let session = result.imported.first?.session ?? result.duplicates.first?.existingSession else {
            throw Refused(description: "importing \(source.lastPathComponent) was interrupted.")
        }
        if summary { SessionState.update(session, with: [SessionState.Key.transcriptOnly: nil]) }
        else if result.imported.first != nil { SessionState.update(session, with: [SessionState.Key.transcriptOnly: true]) }
        return session
    }
}
