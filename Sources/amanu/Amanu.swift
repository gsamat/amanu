import AppKit
import ArgumentParser
import Foundation
import os.lock

private func writeStderr(_ message: String) { FileHandle.standardError.write(Data(message.utf8)) }

@main struct Amanu: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "amanu", abstract: "Local meeting recorder + transcriber. Records mic and system audio as two tracks, then transcribes on-device.", subcommands: [Run.self, Setup.self, Doctor.self, Install.self, Sessions.self, FormatTranscripts.self, ProcessSession.self, TranscribeFile.self, Record.self, AnalyticsCommand.self], defaultSubcommand: Run.self)
    static func main() { main(Runtime.meaningfulArguments(Array(CommandLine.arguments.dropFirst()))) }
}

struct Run: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "run", abstract: "Run the menu-bar daemon (default).")
    @Option(name: .long, help: "Recordings root directory (overrides the config file).") var out: String?
    func run() throws { try MainActor.assumeIsolated { try runMain() } }
    @MainActor private func runMain() throws {
        if SingleInstance.handOverToRunningCopy() {
            writeStderr("amanu is already running\n")
            return
        }
        InterfaceLanguage.adoptFromSystem()
        let app = NSApplication.shared
        app.setActivationPolicy(Config.dockIcon() ? .regular : .accessory)
        DockPresentation.update(state: .idle, elapsed: nil, application: app)
        if ApplicationRelocation.offerMoveIfNeeded() { return }
        if Runtime.shouldHandOffToBundle(bundle: Runtime.appBundle), let bundle = Runtime.appBundle {
            if Runtime.handOffToBundle(bundle, arguments: ["run"] + (out.map { ["--out", $0] } ?? [])) {
                writeStderr("opened Amanu.app — permissions belong to the app, not to this terminal\n")
                return
            }
            writeStderr("warning: could not open Amanu.app; running here instead, and macOS will attribute any permission granted now to this terminal rather than to amanu\n")
        }
        if case .success(true) = AgentCLI.install() { writeStderr("pointed \(AgentCLI.path.path) at this app\n") }
        let root = Config.resolveRoot(cliOverride: out)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        FileManager.default.changeCurrentDirectoryPath(root.path)
        Analytics.start(surface: .app)
        let checks = DoctorReport.run(recordingsRoot: root, includeBackendChecks: false), startupAction = DoctorReport.startupAction(checks: checks, setupPending: SetupState.isPending)
        if !DoctorReport.allOK(checks) {
            writeStderr("startup checks failed:\n")
            DoctorReport.print(checks)
            if startupAction == .refuse {
                let alert = NSAlert()
                (alert.messageText, alert.informativeText) = (StartupAlert.title, StartupAlert.body(for: checks))
                alert.runModal()
                throw ExitCode(1)
            }
        }
        if startupAction == .setup { SetupState.reset() }
        let controller = AppController(root: root, followsConfiguredRoot: out == nil), delegate = AppDelegate()
        delegate.onReopen = { alreadyActive in MainActor.assumeIsolated { controller.toggleWindow(alreadyActive: alreadyActive) } }
        delegate.onPrepareTermination = { completion in MainActor.assumeIsolated { controller.prepareForTermination(completion: completion) } }
        delegate.quitGate = QuitGate(recordingElapsed: { MainActor.assumeIsolated { controller.recordingElapsed } })
        controller.onSetupAvailable = { available in MainActor.assumeIsolated { delegate.setupAvailable(available) } }
        (delegate.onTerminate, delegate.onShowSettings, delegate.onShowSetup, delegate.onImport, delegate.onCheckForUpdates, delegate.onShowAbout) = (
            { MainActor.assumeIsolated { controller.finishForTermination() } }, { MainActor.assumeIsolated { controller.showSettings() } },
            { MainActor.assumeIsolated { controller.showSetup() } }, { MainActor.assumeIsolated { controller.chooseMediaToImport() } },
            { MainActor.assumeIsolated { controller.checkForUpdates() } }, { MainActor.assumeIsolated { controller.showAbout() } })
        (app.delegate, app.mainMenu) = (delegate, Self.mainMenu(settingsTarget: delegate))
        let signalQueue = DispatchQueue(label: "me.samat.amanu.signals", qos: .userInitiated), shutdownStarted = OSAllocatedUnfairLock(initialState: false)
        let termSignals: [DispatchSourceSignal] = [(SIGINT, "\nshutting down\n"), (SIGTERM, "\nSIGTERM — finalizing\n")].map { sig, msg in
            let src = DispatchSource.makeSignalSource(signal: sig, queue: signalQueue)
            src.setEventHandler {
                writeStderr(msg)
                DispatchQueue.main.async {
                    shutdownStarted.withLock { $0 = true }
                    MainActor.assumeIsolated { controller.shutdown() }
                }
                signalQueue.asyncAfter(deadline: .now() + 5) {
                    guard !shutdownStarted.withLock({ $0 }) else { return }
                    writeStderr("main thread unresponsive on signal \(sig) — exiting\n")
                    _exit(128 + sig)
                }
            }
            src.resume()
            signal(sig, SIG_IGN)
            return src
        }
        let sigusr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
        sigusr1.setEventHandler { MainActor.assumeIsolated { controller.toggleRecording() } }
        sigusr1.resume()
        signal(SIGUSR1, SIG_IGN)
        writeStderr("amanu up · recordings → \(root.path) · ^C to quit\n")
        app.run()
        withExtendedLifetime((delegate, termSignals, sigusr1)) {}
    }
}

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check microphone, system audio, and recordings folder.")
    func run() throws {
        let checks = DoctorReport.run(recordingsRoot: Config.resolveRoot(cliOverride: nil))
        DoctorReport.print(checks)
        if !DoctorReport.allOK(checks) { throw ExitCode(1) }
    }
}

@MainActor final class AppController {
    var onSetupAvailable: ((Bool) -> Void)?
    var isRecording: Bool { session != nil }
    var recordingElapsed: TimeInterval? { session.map { Date().timeIntervalSince($0.startedAt) } }
    private var root: URL, pendingRoot: URL?
    private let followsConfiguredRoot: Bool, menuBar = MenuBarController(visible: Config.menuBarIcon()), window = StatusWindow()
    private let transcription = TranscriptionCoordinator(), liveTranscription = LiveTranscriptionCoordinator()
    private let calendar: CalendarWatcher?, autoRecord: AutoRecordController
    private var sweeps: SweepScheduler!, mediaImport: MediaImportCoordinator, session: RecordingSession?
    private var ticker: Timer?, meterTicker: Timer?, network: NetworkMonitor?, settingsApplier: SettingsApplier?, configDiskWatch: ConfigWatch.DiskWatch?
    private var setupRequestObserver: NSObjectProtocol?, recordRequestObserver: NSObjectProtocol?, activateObserver: NSObjectProtocol?, sleepObserver: NSObjectProtocol?, awake: NSObjectProtocol?, recordingActivity: NSObjectProtocol?
    private var recordingsBuilt = false, configWasUnreadable = false, automaticFeaturesStarted = false
    private var mediaImportTask: Task<Void, Never>?, importStop: Task<Void, Never>?, imports = ImportQueue()
    private static let startFailedBanner = "recording-start-failed"
    private lazy var aboutWindow = AboutWindow()
    private lazy var updates = AppUpdates(gate: UpdateGate(isRecording: { [weak self] in self?.isRecording == true }))
    private lazy var settings: SettingsWindow = {
        let w = SettingsWindow()
        (w.isRecording, w.onCalendarGranted) = ({ [weak self] in self?.isRecording == true }, { [weak self] in self?.calendar?.markAuthorized() })
        return w
    }()
    private lazy var setupWindow: SetupWindow = {
        let s = SetupWindow()
        (s.isRecording, s.onCalendarGranted) = ({ [weak self] in self?.isRecording == true }, { [weak self] in self?.calendar?.markAuthorized() })
        s.onFinished = { [weak self] in
            self?.startAutomaticFeatures(requestCalendarAccess: false)
            self?.offerSetup()
        }
        return s
    }()
    private lazy var recordings: RecordingsWindow = {
        recordingsBuilt = true
        let w = RecordingsWindow(root: root)
        (w.onImportFiles, w.onCancelImport, w.onChooseImport) = ({ [weak self] in self?.importFiles($0) }, { [weak self] in self?.cancelImport() }, { [weak self] in self?.chooseMediaToImport() })
        return w
    }()

    init(root: URL, followsConfiguredRoot: Bool = true, autoRecord watcher: AutoRecordController? = nil) {
        self.root = root
        self.followsConfiguredRoot = followsConfiguredRoot
        mediaImport = MediaImportCoordinator(root: root)
        let settings = Config.autoRecord()
        calendar = (Config.useCalendar() || settings.calendar) ? CalendarWatcher() : nil
        self.autoRecord = watcher ?? AutoRecordController(settings: settings, calendar: calendar, canStartRecording: { SetupPermissions.microphone() == .granted })
        sweeps = SweepScheduler(waitForQueue: { [transcription] in await transcription.waitUntilIdle() }, sweep: { [weak self] in
            guard let self else { return }
            await PostProcessor.sweep(root: self.root)
            if recordingsBuilt { recordings.sessionsChanged() }
        })
        (menuBar.onToggle, menuBar.onTogglePause, menuBar.onToggleAutoRecord, menuBar.onOpenFolder, menuBar.onShowRecordings, menuBar.onImport) = (
            { [weak self] in self?.toggle() }, { [weak self] in self?.togglePause() }, { [weak self] in self?.toggleAutoRecord() },
            { [weak self] in self?.openFolder() }, { [weak self] in self?.showRecordings() }, { [weak self] in self?.chooseMediaToImport() })
        (menuBar.onShowWindow, menuBar.onShowSettings, menuBar.onShowSetup, menuBar.onCheckForUpdates, menuBar.onShowAbout, menuBar.onQuit) = (
            { [weak self] in self?.showWindow() }, { [weak self] in self?.showSettings() }, { [weak self] in self?.showSetup() },
            { [weak self] in self?.updates.checkForUpdates() }, { [weak self] in self?.showAbout() }, { NSApp.terminate(nil) })
        menuBar.update(state: .idle, elapsed: nil)
        menuBar.updatesAvailable(updates.isAvailable)
        (window.onToggle, window.onTogglePause, window.onToggleAutoRecord, window.onOpenFolder, window.onShowRecordings, window.onChooseImport) = (
            menuBar.onToggle, menuBar.onTogglePause, menuBar.onToggleAutoRecord, menuBar.onOpenFolder, menuBar.onShowRecordings, menuBar.onImport)
        (window.onToggleLive, window.onImportFiles, window.onCancelImport) = (
            { Config.update(path: ["live_transcription", "enabled"], value: $0 ? true : nil) }, { [weak self] in self?.importFiles($0) }, { [weak self] in self?.cancelImport() })
        window.updateLivePreference(enabled: Config.liveTranscriptionEnabled())
        if Config.showWindowAtLaunch(), !SetupState.isPending { window.show() }
        (autoRecord.currentSession, autoRecord.startRecording, autoRecord.stopRecording) = (
            { [weak self] in self?.session }, { [weak self] t, c in self?.startSession(trigger: t, context: c) ?? false }, { [weak self] in self?.stopSession(reason: $0) })
        RecordingSession.recoverInterrupted(root: root)
        menuBar.updateAutoRecord(enabled: autoRecord.enabled, decision: nil)
        window.updateAutoRecord(enabled: autoRecord.enabled, decision: nil)
        ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        Notifications.install { [weak self] folder in
            if let folder {
                Analytics.track(.artifactOpened, [.artifact: .text(Analytics.Artifact.sessionFolder.rawValue)])
                NSWorkspace.shared.open(folder)
            } else { self?.showWindow() }
        }
        awake = ProcessInfo.processInfo.beginActivity(options: Wakefulness.lifetime, reason: "amanu watches for meetings and answers its command line")
        offerSetup()
        settingsApplier = SettingsApplier(apply: { [weak self] in self?.take($0) }, always: { [weak self] in
            self?.showConfigProblems()
            self?.autoRecord.reloadSettings()
            self?.showAutoRecord()
        })
        configDiskWatch = ConfigWatch.DiskWatch()
        showConfigProblems()
        (setupRequestObserver, activateObserver) = (SetupRequest.observe { [weak self] in self?.showSetup() }, SingleInstance.observe { [weak self] in self?.showWindow() })
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated {
            self?.autoRecord.noteSystemSleep()
            self?.stopSession(reason: "system-sleep")
        } }
        recordRequestObserver = RecordRequest.observe { [weak self] action in
            guard let self else { return }
            switch action {
            case .start where session == nil, .stop where session != nil, .toggle: toggle()
            case .start, .stop: break
            }
        }
        autoRecord.start()
        showAutoRecord()
        if SetupState.isPending { showSetup() } else { startAutomaticFeatures(requestCalendarAccess: true) }
    }

    private func startAutomaticFeatures(requestCalendarAccess: Bool) {
        guard !automaticFeaturesStarted else { return }
        automaticFeaturesStarted = true
        Task { [transcription, root, self] in
            await transcription.setStatusHandler { status in Task { @MainActor [weak self] in self?.showTranscription(status) } }
            await transcription.resumePending(root: root)
            sweeps.request()
        }
        network = NetworkMonitor { [weak self] in Task { @MainActor [weak self] in self?.sweeps.request() } }
        network?.start()
        if requestCalendarAccess { Task { [weak self] in await self?.calendar?.requestAccess() } }
        autoRecord.reloadSettings()
        showAutoRecord()
    }
    func toggleRecording() { toggle() }
    func checkForUpdates() { updates.checkForUpdates() }
    func chooseMediaToImport() { if let files = MediaImportPicker.choose(), !files.isEmpty { importFiles(files) } }
    func importFiles(_ files: [URL]) { if imports.add(files) { startImportRun() } }
    func showWindow() { window.bringToFront() }
    func toggleWindow(alreadyActive: Bool) { if alreadyActive, window.isVisible { window.hide() } else { window.show() } }
    private func activate(_ show: () -> Void) {
        NSApp.activate(ignoringOtherApps: true)
        show()
    }
    func showSettings() { activate { settings.show() } }
    func showAbout() { activate { aboutWindow.show() } }
    func showSetup() {
        NSApp.activate(ignoringOtherApps: true)
        offerSetup()
        setupWindow.show()
    }
    func shutdown() {
        finishForTermination()
        NSApp.terminate(nil)
    }
    func finishForTermination() {
        mediaImportTask?.cancel()
        Task { [mediaImport] in await mediaImport.cancel() }
        stopSession(reason: "app-quit")
    }
    private func startImportRun() {
        let stop = importStop
        mediaImportTask = Task { [weak self, mediaImport, transcription] in
            await stop?.value
            guard let self else { return }
            var combined = MediaImportCoordinator.Result()
            while let batch = imports.nextBatch() {
                let result = await mediaImport.importFiles(batch) { [weak self] u in Task { @MainActor [weak self] in
                    self?.window.updateImport(u)
                    if self?.recordingsBuilt == true { self?.recordings.updateImport(u) }
                } }
                combined.imported += result.imported
                combined.duplicates += result.duplicates
                combined.failures += result.failures
                combined.cancelled = combined.cancelled || result.cancelled
                for imported in result.imported { await transcription.enqueue(imported.session) }
                if result.cancelled { break }
            }
            if Task.isCancelled { combined.cancelled = true }
            window.finishImport(combined)
            if recordingsBuilt { recordings.finishImport(combined) }
            mediaImportTask = nil
            if imports.runEnded() { startImportRun() } else { adoptPendingRoot() }
        }
    }
    func cancelImport() {
        imports.cancel()
        mediaImportTask?.cancel()
        let previous = importStop
        importStop = Task { [mediaImport] in
            await previous?.value
            await mediaImport.cancel()
        }
    }
    func prepareForTermination(completion: @escaping () -> Void) -> Bool {
        guard let running = mediaImportTask else { return false }
        imports.close()
        running.cancel()
        Task { [mediaImport] in
            await mediaImport.cancel()
            await running.value
            completion()
        }
        return true
    }
    private func toggle() {
        if session == nil {
            autoRecord.noteManualStart()
            let s = Config.autoRecord(), mic = MicActivityMonitor.check(callApps: s.callApps, ignoring: s.ignoreApps)
            startSession(trigger: .manual, context: MeetingContext(meeting: calendar?.bestMatch(for: Date()), app: mic.names.first, appFamilies: mic.families))
        } else {
            autoRecord.noteManualStop()
            stopSession(reason: "manual")
        }
    }
    private func togglePause() {
        guard let session else { return }
        if session.isPaused { session.resume() } else { session.pause() }
        tick()
    }
    private func toggleAutoRecord() {
        autoRecord.setEnabled(!autoRecord.enabled)
        showAutoRecord()
    }
    private func showAutoRecord() {
        let decision = autoRecord.enabled ? autoRecord.lastDecision : nil
        menuBar.updateAutoRecord(enabled: autoRecord.enabled, decision: decision)
        window.updateAutoRecord(enabled: autoRecord.enabled, decision: decision)
    }
    private func take(_ change: SettingsApplier.Change) {
        switch change {
        case .liveTranscription(let enabled):
            window.updateLivePreference(enabled: enabled)
            guard let session else { return }
            session.installLiveAudioSinks(mic: nil, system: nil)
            let language = LiveTranscriptionLanguage.prompt(for: Config.transcriptionLanguageHint())
            Task { [liveTranscription] in await liveTranscription.setEnabled(enabled, language: language) }
        case .icons:
            menuBar.setVisible(Config.menuBarIcon())
            let wanted: NSApplication.ActivationPolicy = Config.dockIcon() ? .regular : .accessory
            guard NSApp.activationPolicy() != wanted else { return }
            NSApp.setActivationPolicy(wanted)
            if wanted == .regular { NSApp.activate(ignoringOtherApps: true) }
        case .recordingsRoot(let folder):
            guard followsConfiguredRoot else { return }
            pendingRoot = folder
            adoptPendingRoot()
        }
    }
    private func adoptPendingRoot() {
        guard let folder = pendingRoot, session == nil, mediaImportTask == nil else { return }
        pendingRoot = nil
        guard folder != root.standardizedFileURL else { return }
        root = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.changeCurrentDirectoryPath(folder.path)
        mediaImport = MediaImportCoordinator(root: folder)
        writeStderr("recordings → \(folder.path)\n")
        RecordingSession.recoverInterrupted(root: folder)
        if automaticFeaturesStarted { catchUp() }
        if recordingsBuilt { recordings.setRoot(folder) }
    }
    @discardableResult private func startSession(trigger: RecordingSession.Trigger, context: MeetingContext) -> Bool {
        guard session == nil else { return true }
        let newSession: RecordingSession
        do {
            newSession = try RecordingSession(root: root, context: context, trigger: trigger)
            try newSession.start()
            session = newSession
            writeStderr("● recording (\(trigger.rawValue)) → \(newSession.dir.path)\n")
            if trigger != .manual { notifyUser(title: localised("amanu — recording started", "amanu — запись началась"), body: context.folderSuffix ?? newSession.dir.lastPathComponent, opening: newSession.dir) }
        } catch {
            Analytics.track(.recordingStartFailed, [.trigger: .text(trigger.rawValue), .component: .text((error as? RecordingSession.StartFailure)?.analyticsComponent ?? "unknown"), .reason: .text(Analytics.reason(for: error).rawValue)])
            writeStderr("recording start failed: \(error)\n")
            notifyUser(title: localised("amanu — recording failed", "amanu — не удалось начать запись"), body: (error as? RecordingSession.StartFailure)?.bannerBody ?? "\(error)", replacing: Self.startFailedBanner)
            return false
        }
        recordingActivity = ProcessInfo.processInfo.beginActivity(options: Wakefulness.recording, reason: "amanu is recording a meeting")
        let liveEnabled = Config.liveTranscriptionEnabled(), liveLanguage = LiveTranscriptionLanguage.prompt(for: Config.transcriptionLanguageHint())
        Task { [weak self, liveTranscription] in
            await liveTranscription.beginRecording(enabled: liveEnabled, language: liveLanguage, update: { [weak self] s in Task { @MainActor in self?.showLive(s) } }, attach: { [weak self] sinks in Task { @MainActor in
                guard let self, self.session === newSession else { return }
                newSession.installLiveAudioSinks(mic: sinks?.mic, system: sinks?.system)
            } })
        }
        present(.recording, elapsed: "0:00")
        return true
    }
    private func stopSession(reason: String = "manual") {
        if let recordingActivity { ProcessInfo.processInfo.endActivity(recordingActivity) }
        recordingActivity = nil
        guard let session else { return }
        session.installLiveAudioSinks(mic: nil, system: nil)
        let finished = session.stop(reason: reason), duration = Date().timeIntervalSince(session.startedAt)
        writeStderr("○ stopped (\(reason)) · \(Self.format(duration)) · \(session.dir.path)\n")
        self.session = nil
        present(.idle, elapsed: nil)
        adoptPendingRoot()
        updates.recordingDidFinish()
        let settings = Config.autoRecord()
        if AutoRecordController.shouldDiscard(trigger: session.trigger, reason: reason, duration: duration, settings: settings) {
            let meeting = duration - (AutoRecordController.trailingQuiet(for: reason, settings: settings) ?? 0)
            writeStderr("discarded \(session.dir.lastPathComponent): \(Int(meeting))s of meeting in \(Int(duration))s of recording is under the \(Int(settings.minDuration))s minimum for an automatic recording\n")
            session.discard()
            Task { [liveTranscription] in await liveTranscription.finishRecording() }
            return
        }
        let dir = session.dir, queue = finished ? transcription : nil
        if !finished { writeStderr("not queued: \(dir.lastPathComponent) has no meta.json yet — recovery finishes it at the next launch\n") }
        Task { [liveTranscription] in
            await liveTranscription.finishRecording()
            await queue?.enqueue(dir)
        }
    }
    static func transcriptionLine(for status: TranscriptionCoordinator.Status) -> String? {
        switch status {
        case .idle: nil
        case .transcribing(let name, let queued): queued > 0 ? localised("transcribing \(name) · \(queued) queued", "расшифровываю \(name) · в очереди \(queued)") : localised("transcribing \(name)", "расшифровываю \(name)")
        case .failed(let name): localised("transcription failed · \(name)", "не удалось расшифровать · \(name)")
        }
    }
    private func showConfigProblems() {
        let headline = Config.problems().first?.headline, unreadable = Config.unreadableReason != nil
        menuBar.updateConfigProblem(headline)
        window.updateConfigProblem(headline)
        defer { configWasUnreadable = unreadable }
        if configWasUnreadable, !unreadable, automaticFeaturesStarted { catchUp() }
    }
    private func catchUp() {
        let folder = root
        Task { [transcription, weak self] in
            await transcription.resumePending(root: folder)
            self?.sweeps.request()
        }
    }
    private func showTranscription(_ status: TranscriptionCoordinator.Status) {
        let text = Self.transcriptionLine(for: status)
        menuBar.updateTranscription(text)
        window.updateTranscription(text)
        if recordingsBuilt { recordings.sessionsChanged() }
    }
    private func showLive(_ snapshot: LiveTranscriptionCoordinator.Snapshot) {
        window.updateLive(snapshot)
        switch snapshot.status {
        case .overloaded, .error: session?.installLiveAudioSinks(mic: nil, system: nil)
        case .idle, .paused, .loading, .live, .modelMissing: break
        }
    }
    private func offerSetup() {
        let available = SetupState.isPending
        menuBar.setupAvailable(available)
        onSetupAvailable?(available)
    }
    private func present(_ state: MenuBarController.State, elapsed: String?) {
        menuBar.update(state: state, elapsed: elapsed)
        window.update(state: state, elapsed: elapsed)
        DockPresentation.update(state: state, elapsed: elapsed)
        if state != .recording {
            meterTicker?.invalidate()
            meterTicker = nil
        } else if meterTicker == nil {
            let timer = Timer(timeInterval: 0.04, repeats: true) { [weak self] _ in MainActor.assumeIsolated {
                guard let self, self.window.wantsAudioLevels, let levels = self.session?.takeMeterPeaks() else { return }
                self.window.updateAudioLevels(mic: levels.mic, system: levels.system)
            } }
            timer.tolerance = 0.01
            RunLoop.main.add(timer, forMode: .common)
            meterTicker = timer
        }
    }
    private func tick() {
        showAutoRecord()
        if let session { present(session.isPaused ? .paused : .recording, elapsed: Self.format(Date().timeIntervalSince(session.startedAt))) }
    }
    private func openFolder() {
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        Analytics.track(.artifactOpened, [.artifact: .text(Analytics.Artifact.recordingsRoot.rawValue)])
        NSWorkspace.shared.open(root)
    }
    private func showRecordings() {
        recordings.onRetranscribe = { [weak self, transcription] _ in
            guard let root = self?.root else { return }
            Task { await transcription.resumePending(root: root) }
        }
        activate { recordings.show() }
    }
    nonisolated static func format(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval)), h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

@MainActor enum DockPresentation {
    static func update(state: MenuBarController.State, elapsed: String?, application: NSApplication = .shared) { application.dockTile.badgeLabel = state == .idle ? nil : elapsed }
}
