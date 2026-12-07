import Foundation

struct RecordingInProgress: Sendable {
    let dir: URL, pid: Int32, started: Date?, ownerIsAlive: Bool
}

@MainActor final class RecordingSession {
    enum StartFailure: Error, CustomStringConvertible {
        case systemAudio(Error), microphone(Error)
        var analyticsComponent: String { if case .systemAudio = self { "system_audio" } else { "microphone" } }
        var description: String {
            switch self {
            case .systemAudio(let error): "system audio: \(error)"
            case .microphone(let error): "microphone: \(error)"
            }
        }
        var bannerBody: String {
            switch self {
            case .microphone: localised("The microphone wouldn't start, so this call is not being recorded. If it keeps happening, quit and reopen amanu.", "Микрофон не запустился, звонок не записывается. Если повторяется — закройте и снова откройте amanu.")
            case .systemAudio: localised("System audio wouldn't start, so this call is not being recorded. Check the permission in amanu Setup.", "Системный звук не запустился, звонок не записывается. Проверьте разрешение в настройках amanu.")
            }
        }
    }
    enum Trigger: String { case manual, micActivity = "mic-activity", calendar }
    typealias FileWriter = (Data, URL) throws -> Void
    typealias LiveAudioSink = LiveAudioBufferRelay.Sink

    let dir: URL, startedAt = Date(), context: MeetingContext, trigger: Trigger
    var title: String? { context.title }
    var stalledTracks: Set<String> { trackEverStalled }
    private(set) var isPaused = false
    var lastMicSoundAt: Date? { mic.lastSoundAt }
    var lastSystemSoundAt: Date? { system.lastSoundAt }
    var levelsMeasurable: Bool { mic.levelMeasurable && system.levelMeasurable }

    private let mic: MicTrackRecorder, system: SystemTrackRecorder, writeFile: FileWriter
    nonisolated private static let manifestFile = ".recording.json"
    private static let watchdogInterval: TimeInterval = 15, stallThreshold: TimeInterval = 45
    private var watchdog: Timer?, tapFamilies: [String]
    private var trackSize: [String: Int64] = [:], trackLastGrew: [String: Date] = [:], trackStalled: Set<String> = [], trackEverStalled: Set<String> = []
    private var pausedFor: TimeInterval = 0, pausedSince: Date?, farEndWarningShown = false, liveAudioEverInstalled = false, manifestOffsetsWritten = false
    private static let folderFormat: DateFormatter = {
        let f = DateFormatter()
        (f.dateFormat, f.locale) = ("yyyy.MM.dd-HHmm", Locale(identifier: "en_US_POSIX"))
        return f
    }()

    init(root: URL, context: MeetingContext = .empty, trigger: Trigger = .manual, mic: MicTrackRecorder? = nil, system: SystemTrackRecorder? = nil, writeFile: @escaping FileWriter = RecordingSession.durableWrite) throws {
        self.context = context
        self.trigger = trigger
        self.tapFamilies = context.appFamilies
        self.mic = mic ?? MicRecorder()
        self.system = system ?? SystemAudioRecorder()
        self.writeFile = writeFile
        let base = Self.folderFormat.string(from: startedAt) + (context.folderSuffix.map { " " + $0 } ?? "")
        var candidate = root.appendingPathComponent(base, isDirectory: true), n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = root.appendingPathComponent("\(base)-\(n)", isDirectory: true)
            n += 1
        }
        try FileManager.default.createDirectory(at: candidate, withIntermediateDirectories: true)
        dir = candidate
    }

    func start(systemAudioScope: String = Config.systemAudioScope()) throws {
        let scope: SystemAudioRecorder.Scope = (systemAudioScope == "app" && !tapFamilies.isEmpty) ? .apps(tapFamilies) : .everything
        writeManifest()
        do { try system.start(writingTo: dir.appendingPathComponent("system.caf"), scope: scope) } catch {
            abandonFolder()
            throw StartFailure.systemAudio(error)
        }
        do { try mic.start(writingTo: dir.appendingPathComponent("mic.caf"), callApps: tapFamilies) } catch {
            system.stop()
            abandonFolder()
            throw StartFailure.microphone(error)
        }
        Analytics.track(.recordingStarted, [.trigger: .text(trigger.rawValue)])
        let watchdog = Timer(timeInterval: Self.watchdogInterval, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.checkTrackLiveness() } }
        RunLoop.main.add(watchdog, forMode: .common)
        self.watchdog = watchdog
    }
    private func abandonFolder() { do { try FileManager.default.removeItem(at: dir) } catch { try? FileManager.default.removeItem(at: dir.appendingPathComponent(Self.manifestFile)) } }

    @discardableResult func stop(reason: String = "manual") -> Bool {
        watchdog?.invalidate()
        watchdog = nil
        if pausedSince != nil { resume() }
        mic.stop()
        system.stop()
        let ended = Date(), iso = ISO8601DateFormatter()
        let systemAudio: String = if case .apps(let families) = system.scope { "app: " + families.sorted().joined(separator: ", ") } else { "all" }
        var meta: [String: Any] = [
            "started": iso.string(from: startedAt), "ended": iso.string(from: ended),
            "duration_seconds": Int(ended.timeIntervalSince(startedAt)), "files": ["mic": "mic.caf", "system": "system.caf"],
            "start_offset_ms": Self.startOffsets(mic: mic.firstBufferAt, system: system.firstBufferAt),
            "trigger": trigger.rawValue, "stop_reason": reason, "system_audio": systemAudio, "mic_capture": mic.capture.meta,
        ]
        if let title { meta["title"] = title }
        meta.merge(context.metaFields) { current, _ in current }
        if pausedFor > 0 { meta["paused_seconds"] = Int(pausedFor) }
        if !trackEverStalled.isEmpty { meta["stalled_tracks"] = trackEverStalled.sorted() }
        let restarts = mic.restarts
        if !restarts.isEmpty { meta["mic_restarts"] = restarts.map { $0.meta(iso: iso) } }
        let finished: Bool
        do {
            try writeFile(Self.json(meta), dir.appendingPathComponent("meta.json"))
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(Self.manifestFile))
            finished = true
        } catch {
            Self.reportMetaFailure(error, in: dir)
            writeManifest(stopped: meta)
            finished = false
        }
        let length = ended.timeIntervalSince(startedAt), systemHeardSomething = system.lastSoundAt != nil
        Analytics.track(.recordingFinished, [.trigger: .text(trigger.rawValue), .durationBucket: Analytics.durationBucket(seconds: length), .liveUsed: .flag(liveAudioEverInstalled), .systemAudio: .flag(systemHeardSomething)])
        if !systemHeardSomething, length > 60 { Analytics.track(.systemTrackSilent, [.durationBucket: Analytics.durationBucket(seconds: length)]) }
        return finished
    }

    func installLiveAudioSinks(mic micSink: LiveAudioSink?, system systemSink: LiveAudioSink?) {
        if micSink != nil || systemSink != nil { liveAudioEverInstalled = true }
        mic.installLiveAudioSink(micSink)
        system.installLiveAudioSink(systemSink)
    }
    func pause() {
        guard !isPaused else { return }
        (isPaused, pausedSince) = (true, Date())
        mic.setLiveAudioPaused(true)
        system.setLiveAudioPaused(true)
        (mic.isMuted, system.isMuted) = (true, true)
    }
    func resume() {
        guard isPaused else { return }
        if let since = pausedSince { pausedFor += Date().timeIntervalSince(since) }
        (isPaused, pausedSince, mic.isMuted, system.isMuted) = (false, nil, false, false)
        mic.setLiveAudioPaused(false)
        system.setLiveAudioPaused(false)
    }
    func takeMeterPeaks() -> (mic: Float?, system: Float?) { isPaused ? (nil, nil) : (mic.takeMeterPeak(), system.takeMeterPeak()) }
    func discard() {
        Analytics.track(.recordingDiscarded, [.trigger: .text(trigger.rawValue), .durationBucket: Analytics.durationBucket(seconds: Date().timeIntervalSince(startedAt))])
        try? FileManager.default.removeItem(at: dir)
    }

    nonisolated static func inProgress(root: URL) -> [RecordingInProgress] {
        let fm = FileManager.default, iso = ISO8601DateFormatter()
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        return entries.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { dir in
            let manifestURL = dir.appendingPathComponent(manifestFile)
            guard fm.fileExists(atPath: manifestURL.path), !fm.fileExists(atPath: dir.appendingPathComponent("meta.json").path),
                  let data = try? Data(contentsOf: manifestURL), let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let pid = manifest["pid"] as? Int32 else { return nil }
            return RecordingInProgress(dir: dir, pid: pid, started: (manifest["started"] as? String).flatMap { iso.date(from: $0) }, ownerIsAlive: processIsAlive(pid))
        }
    }

    @discardableResult static func recoverInterrupted(root: URL, writeFile: FileWriter = RecordingSession.durableWrite) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return [] }
        var recovered: [URL] = []
        for dir in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let manifestURL = dir.appendingPathComponent(manifestFile)
            guard fm.fileExists(atPath: manifestURL.path) else { continue }
            guard !fm.fileExists(atPath: dir.appendingPathComponent("meta.json").path) else {
                try? fm.removeItem(at: manifestURL)
                continue
            }
            guard let data = try? Data(contentsOf: manifestURL), let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                FileHandle.standardError.write(Data("unreadable manifest in \(dir.lastPathComponent) — leaving it alone\n".utf8))
                continue
            }
            if let pid = manifest["pid"] as? Int32, processIsAlive(pid) { continue }
            let files = (manifest["files"] as? [String: String]) ?? [:]
            let attrs = files.values.compactMap { try? fm.attributesOfItem(atPath: dir.appendingPathComponent($0).path) }
            guard let largest = attrs.compactMap({ $0[.size] as? Int64 }).max(), largest > 0 else {
                FileHandle.standardError.write(Data("interrupted session \(dir.lastPathComponent) has no audio — removing it\n".utf8))
                removeEmptySession(dir)
                continue
            }
            let iso = ISO8601DateFormatter(), started = (manifest["started"] as? String).flatMap { iso.date(from: $0) }
            let ended = attrs.compactMap { $0[.modificationDate] as? Date }.max() ?? Date()
            var meta: [String: Any] = [
                "started": iso.string(from: started ?? ended), "ended": iso.string(from: ended),
                "duration_seconds": Int(ended.timeIntervalSince(started ?? ended)), "files": files,
                "start_offset_ms": manifest["start_offset_ms"] as? [String: Int] ?? [:],
                "trigger": manifest["trigger"] as? String ?? Trigger.manual.rawValue, "stop_reason": "recovered-after-crash", "recovered": true,
            ]
            for key in ["title", "app"] { if let v = manifest[key] as? String { meta[key] = v } }
            if let calendar = manifest["calendar"] as? [String: Any] { meta["calendar"] = calendar }
            if let stopped = manifest["meta"] as? [String: Any] {
                meta = stopped
                meta["recovered"] = true
            }
            do { try writeFile(json(meta), dir.appendingPathComponent("meta.json")) } catch {
                reportMetaFailure(error, in: dir)
                continue
            }
            try? fm.removeItem(at: manifestURL)
            Analytics.track(.sessionInterrupted, [.trigger: .text(manifest["trigger"] as? String ?? Trigger.manual.rawValue), .durationBucket: Analytics.durationBucket(seconds: ended.timeIntervalSince(started ?? ended))])
            recovered.append(dir)
        }
        if !recovered.isEmpty {
            FileHandle.standardError.write(Data("recovered \(recovered.count) interrupted recording(s)\n".utf8))
            notifyUser(title: localised("amanu — interrupted recording recovered", "amanu — прерванная запись восстановлена"), body: recovered.map(\.lastPathComponent).joined(separator: ", "))
        }
        return recovered
    }

    nonisolated static func processIsAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
    nonisolated static func json(_ object: [String: Any]) throws -> Data { try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) }
    private static func removeEmptySession(_ dir: URL) {
        let fm = FileManager.default, contents = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])) ?? []
        let onlyEmpty = contents.allSatisfy { item in
            if item.lastPathComponent == manifestFile { return true }
            let values = try? item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            return values?.isRegularFile == true && (values?.fileSize ?? 1) == 0
        }
        try? fm.removeItem(at: onlyEmpty ? dir : dir.appendingPathComponent(manifestFile))
    }
    private func writeManifest(stopped: [String: Any]? = nil) {
        var manifest: [String: Any] = ["started": ISO8601DateFormatter().string(from: startedAt), "files": ["mic": "mic.caf", "system": "system.caf"], "trigger": trigger.rawValue]
        if let stopped { manifest["meta"] = stopped } else { manifest["pid"] = ProcessInfo.processInfo.processIdentifier }
        if let title { manifest["title"] = title }
        manifest.merge(context.metaFields) { current, _ in current }
        if mic.firstBufferAt != nil || system.firstBufferAt != nil { manifest["start_offset_ms"] = Self.startOffsets(mic: mic.firstBufferAt, system: system.firstBufferAt) }
        do { try writeFile(Self.json(manifest), dir.appendingPathComponent(Self.manifestFile)) } catch {
            FileHandle.standardError.write(Data("couldn't write the recording manifest in \(dir.lastPathComponent): \(error)\n".utf8))
        }
    }
    nonisolated static func startOffsets(mic: Date?, system: Date?) -> [String: Int] {
        guard let earliest = [mic, system].compactMap({ $0 }).min() else { return ["mic": 0, "system": 0] }
        let offset: (Date?) -> Int = { $0.map { Int($0.timeIntervalSince(earliest) * 1000) } ?? 0 }
        return ["mic": offset(mic), "system": offset(system)]
    }
    nonisolated static func durableWrite(_ data: Data, _ url: URL) throws {
        let fm = FileManager.default, temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temporary.path, contents: nil) else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path]) }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard rename(temporary.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }
    nonisolated static func reportMetaFailure(_ error: Error, in dir: URL) {
        FileHandle.standardError.write(Data("couldn't write meta.json in \(dir.lastPathComponent): \(error)\n".utf8))
        notifyUser(title: localised("amanu: couldn't save the recording's details", "amanu: не удалось сохранить сведения о записи"), body: localised("The audio is kept and will be picked up again at the next launch. Is the disk full?", "Звук сохранён и будет подхвачен при следующем запуске. Не заполнен ли диск?"), opening: dir)
    }

    func checkTrackLiveness(now: Date = Date()) {
        for name in ["mic", "system"] {
            let size = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("\(name).caf").path))?[.size] as? Int64
            if let size, size != trackSize[name] {
                (trackSize[name], trackLastGrew[name]) = (size, now)
                if trackStalled.remove(name) != nil {
                    notifyUser(title: localised("amanu: \(name) track recovered", "amanu: дорожка \(name) снова пишется"), body: localised("\(name) audio is being written again.", "Звук \(name) снова записывается."), opening: dir)
                }
                continue
            }
            let last = trackLastGrew[name] ?? startedAt
            guard !trackStalled.contains(name), now.timeIntervalSince(last) >= Self.stallThreshold else { continue }
            trackStalled.insert(name)
            trackEverStalled.insert(name)
            let silentFor = Int(now.timeIntervalSince(last))
            notifyUser(title: localised("amanu: \(name) track stalled", "amanu: дорожка \(name) встала"), body: size == nil ? localised("There is no \(name) track being written — the recording may be incomplete.", "Дорожка \(name) не записывается — запись может быть неполной.") : localised("No \(name) audio written for \(silentFor)s — the recording may be incomplete.", "Звук \(name) не пишется уже \(silentFor) с — запись может быть неполной."), opening: dir)
        }
        followCallApp(now: now)
        mic.follow(callApps: tapFamilies)
        mic.checkRoute()
        if !manifestOffsetsWritten, mic.firstBufferAt != nil, system.firstBufferAt != nil {
            manifestOffsetsWritten = true
            writeManifest()
        }
    }
    private func followCallApp(now: Date) {
        if case .apps = system.scope {
            let s = Config.autoRecord(), mic = MicActivityMonitor.check(callApps: s.callApps, ignoring: s.ignoreApps)
            let families = Array(Set(tapFamilies).union(mic.families)).sorted()
            if families != tapFamilies { tapFamilies = families }
            system.refresh(scope: .apps(tapFamilies))
        }
        guard !farEndWarningShown, !isPaused, Self.shouldWarnAboutFarEndSilence(scope: system.scope, recordingStartedAt: startedAt, micLastSoundAt: mic.lastSoundAt, systemLastSoundAt: system.lastSoundAt, now: now) else { return }
        let mins = Int(now.timeIntervalSince(system.lastSoundAt ?? startedAt) / 60)
        farEndWarningShown = true
        let detail: (String, String) = if case .apps = system.scope {
            ("Recording only \(tapFamilies.joined(separator: ", ")) and it has been silent for \(mins) min. Set system_audio to \"all\" if this is wrong.", "Пишется только \(tapFamilies.joined(separator: ", ")), и там тихо уже \(mins) мин. Если это неверно, поставьте system_audio в \"all\".")
        } else {
            ("Nothing has been heard on the system track for \(mins) min. Check the call output and System Audio Recording permission.", "На системной дорожке ничего не слышно уже \(mins) мин. Проверьте выход звука звонка и разрешение на запись системного аудио.")
        }
        notifyUser(title: localised("amanu: nothing from the far end", "amanu: от дальней стороны ничего нет"), body: localised(detail.0, detail.1))
    }
    nonisolated static func shouldWarnAboutFarEndSilence(scope: SystemAudioRecorder.Scope, recordingStartedAt: Date, micLastSoundAt: Date?, systemLastSoundAt: Date?, now: Date) -> Bool {
        _ = scope
        return (micLastSoundAt.map { now.timeIntervalSince($0) < 120 } ?? false) && now.timeIntervalSince(systemLastSoundAt ?? recordingStartedAt) > 300
    }
}
