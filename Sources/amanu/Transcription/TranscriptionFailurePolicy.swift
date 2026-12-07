import Foundation

enum TranscriptionFailurePolicy {
    enum Outcome: Equatable { case environmental, counted(attempts: Int), retired }
    static let maxAttempts = 3
    private static let networkErrorCodes: Set<URLError.Code> = [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed, .secureConnectionFailed]
    static func hasGivenUp(on dir: URL) -> Bool { SessionState.value(dir, SessionState.Key.transcriptionFailed) != nil }
    static func looksLikeNetworkTrouble(_ error: Error) -> Bool {
        if let urlError = error as? URLError { return networkErrorCodes.contains(urlError.code) }
        let text = "\(error)"
        return text.contains("offline") || text.contains("timed out")
    }
    static func isEnvironmental(_ error: Error) -> Bool { (error as? TranscriptionFailure)?.isEnvironmental == true || looksLikeNetworkTrouble(error) }
    static func reason(for error: Error) -> Analytics.Reason {
        if looksLikeNetworkTrouble(error) { return .noNetwork }
        switch error {
        case is EnginePreparationFailed: return .noModel
        case is EngineResolver.EngineUnavailable: return .noKey
        case let failure as CloudHTTP.Failure:
            return switch failure {
            case .unauthorized: .noKey
            case .rejected: .refused
            case .unavailable: .httpError
            case .malformed: .unknown
            }
        case let failure as TranscriptionFailure where failure.isEnvironmental: return .noKey
        case let failure as TranscriptionFailure where failure.isPermanent: return .refused
        default: return Analytics.reason(for: error)
        }
    }
    @discardableResult
    static func record(_ error: Error, for dir: URL, engine: TranscriptionEngine?, notify: Bool = true) -> Outcome {
        func log(_ message: String) { appendSessionLog(message, to: dir) }
        func alert(_ title: String, _ suffix: String = localised(" — see transcribe.log", " — подробности в transcribe.log")) {
            notifyUser(title: title, body: dir.lastPathComponent + suffix, opening: dir)
        }
        let engineName = engine?.name ?? Config.transcriptionEngine()
        func report(_ outcome: Analytics.Outcome) {
            Analytics.track(.transcriptFailed, [
                .engine: .text(engineName),
                .model: .text(AnalyticsCatalogue.transcriptionModel(engine: engineName, provenance: engine?.model ?? "")),
                .reason: .text(reason(for: error).rawValue),
                .outcome: .text(outcome.rawValue),
            ])
        }
        if isEnvironmental(error) {
            SessionState.update(dir, with: [SessionState.Key.transcriptionDeferred: true])
            report(.deferred)
            log("not counted against this recording — the problem is this Mac's, and the recording is offered again once there is more to transcribe")
            if notify { alert(localised("amanu — transcription is waiting", "amanu — расшифровка ждёт")) }
            return .environmental
        }
        let permanent = (error as? TranscriptionFailure)?.isPermanent ?? false
        let attempts = (SessionState.value(dir, SessionState.Key.transcriptionAttempts) as? Int ?? 0) + 1
        let gaveUp = permanent || attempts >= maxAttempts
        report(gaveUp ? .gaveUp : .deferred)
        var fields: [String: Any?] = [SessionState.Key.transcriptionAttempts: attempts, SessionState.Key.transcriptionDeferred: gaveUp ? nil : true]
        if gaveUp {
            fields[SessionState.Key.transcriptionFailed] = "\(error)"
            SessionState.update(dir, with: fields)
            log(permanent ? "giving up: \(error) — retrying cannot change this" : "giving up after \(attempts) attempts")
            alert(localised("amanu — transcription gave up", "amanu — расшифровка не вышла"), localised(" — audio kept, see transcribe.log", " — звук сохранён, подробности в transcribe.log"))
            if error is ParakeetEngine.OversizedAudio { return .retired }
            do {
                try SessionClaim.acquire(dir, stage: .transcribe)
                TrackCompressor.compress(sessionDir: dir)
                TranscriptionScratch.remove(in: dir)
                SessionClaim.release(dir)
            } catch { log("audio left uncompressed — \(error)") }
            return .retired
        }
        SessionState.update(dir, with: fields)
        alert(localised("amanu — transcription failed", "amanu — расшифровка не удалась"))
        return .counted(attempts: attempts)
    }
}

struct EnginePreparationFailed: TranscriptionFailure, CustomStringConvertible {
    let engine: String, underlying: Error
    var isPermanent: Bool { false }
    var isEnvironmental: Bool { true }
    var description: String { "\(engine) could not be prepared: \(underlying)" }
}
