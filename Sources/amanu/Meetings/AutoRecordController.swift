import Foundation

@MainActor protocol AutoRecordedSession: AnyObject {
    var startedAt: Date { get }
    var trigger: RecordingSession.Trigger { get }
    var lastMicSoundAt: Date? { get }
    var lastSystemSoundAt: Date? { get }
    var levelsMeasurable: Bool { get }
    var isPaused: Bool { get }
}
extension AutoRecordedSession { var isPaused: Bool { false } }
extension RecordingSession: AutoRecordedSession {}

@MainActor protocol MeetingCalendar: AnyObject {
    func justStarted(now: Date, window: TimeInterval) -> [CalendarWatcher.Meeting]
    func bestMatch(for date: Date) -> CalendarWatcher.Meeting?
}
extension CalendarWatcher: MeetingCalendar {}

@MainActor final class AutoRecordController {
    var currentSession: (() -> AutoRecordedSession?)?, startRecording: ((RecordingSession.Trigger, MeetingContext) -> Bool)?, stopRecording: ((String) -> Void)?
    private(set) var lastDecision = localised("ready", "готов"), enabled: Bool, phase: Phase = .watching
    enum Phase: Equatable { case watching, recording, standingDown(StandDown), backingOff(until: Date) }
    enum StandDown: Equatable { case manualStop, backstop(String) }

    private let calendar: MeetingCalendar?, loadSettings: () -> Config.AutoRecordSettings, saveEnabled: (Bool) -> Bool
    private let canStartRecording: () -> Bool, checkMic: (Config.AutoRecordSettings) -> MicActivityMonitor.Result, now: () -> Date
    private var timer: Timer?, micActiveSince: Date?, micIdleSince: Date?, currentEventEnd: Date?, lastCalendarCheck = Date.distantPast
    private var handledOccurrences: [String: Date] = [:], startFailures = 0, observedSession: ObjectIdentifier?, micTakenDuringSession = false
    private static let tick: TimeInterval = 1, calendarInterval: TimeInterval = 25, calendarWindow: TimeInterval = 3 * 60
    nonisolated static let calendarEndQuiet: TimeInterval = 60, calendarJoinGrace: TimeInterval = 10 * 60, firstRetry: TimeInterval = 30, longestRetry: TimeInterval = 10 * 60
    nonisolated static let backstopReasons: Set<String> = ["max-duration", "silence"]

    init(settings: Config.AutoRecordSettings, calendar: MeetingCalendar?, loadSettings: @escaping () -> Config.AutoRecordSettings = Config.autoRecord, saveEnabled: @escaping (Bool) -> Bool = AutoRecordController.writeEnabled, canStartRecording: @escaping () -> Bool = { true }, checkMic: @escaping (Config.AutoRecordSettings) -> MicActivityMonitor.Result = { MicActivityMonitor.check(callApps: $0.callApps, ignoring: $0.ignoreApps) }, now: @escaping () -> Date = Date.init) {
        self.enabled = settings.enabled
        self.calendar = calendar
        self.loadSettings = loadSettings
        self.saveEnabled = saveEnabled
        self.canStartRecording = canStartRecording
        self.checkMic = checkMic
        self.now = now
    }

    func start() {
        timer?.invalidate()
        let timer = Timer(timeInterval: Self.tick, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        tick()
    }
    func stop() {
        timer?.invalidate()
        timer = nil
    }
    @discardableResult func setEnabled(_ on: Bool) -> Bool {
        let saved = saveEnabled(on)
        reloadSettings()
        return saved
    }
    func reloadSettings() { apply(enabled: loadSettings().enabled) }
    nonisolated static func writeEnabled(_ on: Bool) -> Bool { Config.update(path: ["auto_record", "enabled"], value: on ? nil : false) }
    func noteManualStart() { (currentEventEnd, phase) = (nil, .watching) }
    func noteSystemSleep() { (micActiveSince, micIdleSince) = (nil, nil) }
    func noteManualStop() {
        (phase, micActiveSince, currentEventEnd) = (.standingDown(.manualStop), nil, nil)
        if let event = calendar?.bestMatch(for: now()) { markHandled(event) }
    }
    private func apply(enabled newValue: Bool) {
        guard newValue != enabled else { return }
        (enabled, micActiveSince, startFailures) = (newValue, nil, 0)
        if !newValue {
            if phase != .recording { phase = .watching }
            lastDecision = localised("auto-record off", "автозапись выключена")
        }
    }
    func tick() {
        let settings = loadSettings()
        apply(enabled: settings.enabled)
        let now = now()
        if let session = currentSession?(), now.timeIntervalSince(session.startedAt) > settings.maxDuration {
            stop("max-duration", decision: localised("stopped at the duration ceiling", "остановила на пределе длительности"))
        } else if !enabled {
            lastDecision = localised("auto-record off", "автозапись выключена")
        } else {
            let mic = checkMic(settings)
            (micActiveSince, micIdleSince) = mic.active ? (micActiveSince ?? now, nil) : (nil, micIdleSince ?? now)
            if let session = currentSession?() {
                observe(session, mic: mic)
                evaluateStop(session: session, settings: settings, now: now, mic: mic)
            } else {
                if phase == .recording { phase = .watching }
                observedSession = nil
                evaluateStart(settings: settings, now: now, mic: mic)
            }
        }
    }
    private func observe(_ session: AutoRecordedSession, mic: MicActivityMonitor.Result) {
        if observedSession != ObjectIdentifier(session) { (observedSession, micTakenDuringSession) = (ObjectIdentifier(session), false) }
        if mic.active { micTakenDuringSession = true }
        phase = .recording
    }
    private func evaluateStart(settings: Config.AutoRecordSettings, now: Date, mic: MicActivityMonitor.Result) {
        let callOver = !mic.active && (micIdleSince.map { now.timeIntervalSince($0) } ?? 0) > settings.stopDelay
        if callOver { startFailures = 0 }
        switch phase {
        case .standingDown(let why) where !callOver:
            lastDecision = why == .manualStop ? localised("paused after a manual stop until the call ends", "пауза после ручной остановки до конца звонка") : localised("stopped by a safety limit — waiting for the call app to let go of the mic", "остановлено ограничителем — жду, пока приложение освободит микрофон")
            return
        case .backingOff(let until) where now < until:
            lastDecision = Self.retryDecision(Int(until.timeIntervalSince(now).rounded(.up)))
            return
        case .standingDown, .backingOff: phase = .watching
        case .watching, .recording: break
        }
        guard canStartRecording() else {
            lastDecision = localised("waiting for microphone access", "жду разрешения на микрофон")
            return
        }
        if settings.calendar, let calendar, now.timeIntervalSince(lastCalendarCheck) >= Self.calendarInterval {
            lastCalendarCheck = now
            if let event = calendar.justStarted(now: now, window: Self.calendarWindow).first(where: { handledOccurrences[Self.occurrenceKey($0)] == nil }) {
                if attemptStart(.calendar, MeetingContext(meeting: event, app: mic.names.first, appFamilies: mic.families), now: now) {
                    markHandled(event)
                    (currentEventEnd, lastDecision) = (event.end, localised("started from calendar: ", "начала по календарю: ") + event.title)
                }
                return
            }
        }
        if !settings.micActivity {
            lastDecision = localised("ready, watching the calendar", "готов, слежу за календарём")
        } else if let since = micActiveSince {
            let held = now.timeIntervalSince(since)
            if held < settings.startDelay {
                lastDecision = localised("\(mic.names.joined(separator: ", ")) on the mic for \(Int(held))s", "\(mic.names.joined(separator: ", ")) держит микрофон \(Int(held)) с")
            } else {
                let event = calendar?.bestMatch(for: now)
                if attemptStart(.micActivity, MeetingContext(meeting: event, app: mic.names.first, appFamilies: mic.families), now: now) {
                    if let event { markHandled(event) }
                    (currentEventEnd, lastDecision) = (event?.end, localised("started from mic activity (\(mic.names.first ?? "call app"))", "начала по микрофону (\(mic.names.first ?? "приложение звонка"))"))
                }
            }
        } else {
            lastDecision = mic.allHolders.isEmpty ? localised("ready", "готов") : localised("mic held by ", "микрофон занят: ") + mic.allHolders.joined(separator: ", ") + localised(" — not a call app", " — это не приложение для звонков")
        }
    }
    private func attemptStart(_ trigger: RecordingSession.Trigger, _ context: MeetingContext, now: Date) -> Bool {
        if startRecording?(trigger, context) == true {
            (phase, startFailures) = (.recording, 0)
            return true
        }
        startFailures += 1
        let wait = Self.retryDelay(afterFailures: startFailures)
        (phase, lastDecision) = (.backingOff(until: now.addingTimeInterval(wait)), Self.retryDecision(Int(wait)))
        return false
    }
    private static func retryDecision(_ seconds: Int) -> String { localised("couldn't start recording — trying again in \(seconds)s", "не удалось начать запись — повторю через \(seconds) с") }
    nonisolated static func retryDelay(afterFailures failures: Int) -> TimeInterval { min(firstRetry * pow(2, Double(max(0, min(failures - 1, 16)))), longestRetry) }
    private static func occurrenceKey(_ event: CalendarWatcher.Meeting) -> String { "\(event.id)@\(Int(event.start.timeIntervalSince1970))" }
    private func markHandled(_ event: CalendarWatcher.Meeting) {
        handledOccurrences[Self.occurrenceKey(event)] = event.start
        handledOccurrences = handledOccurrences.filter { $0.value > now().addingTimeInterval(-86_400) }
    }
    private func evaluateStop(session: AutoRecordedSession, settings: Config.AutoRecordSettings, now: Date, mic: MicActivityMonitor.Result) {
        guard session.trigger != .manual else {
            lastDecision = localised("manual recording in progress", "идёт ручная запись")
            return
        }
        let micQuietFor = now.timeIntervalSince(session.lastMicSoundAt ?? session.startedAt), farEndQuietFor = now.timeIntervalSince(session.lastSystemSoundAt ?? session.startedAt), micIdleFor = micIdleSince.map { now.timeIntervalSince($0) } ?? 0
        if !session.isPaused, session.levelsMeasurable, min(micQuietFor, farEndQuietFor) > settings.silenceStop {
            stop("silence", decision: localised("stopped after \(Int(settings.silenceStop / 60)) min of silence", "остановила после \(Int(settings.silenceStop / 60)) мин тишины"))
        } else if let end = currentEventEnd, now > end.addingTimeInterval(120), !mic.active, farEndQuietFor > Self.calendarEndQuiet {
            stop("calendar-event-ended", decision: localised("stopped — calendar event ended", "остановила — событие календаря кончилось"))
        } else if session.trigger == .calendar, !micTakenDuringSession, now.timeIntervalSince(session.startedAt) < Self.calendarJoinGrace {
            lastDecision = localised("waiting for the call to be joined", "жду, когда подключатся к звонку")
        } else if !mic.active, micIdleFor > settings.stopDelay, farEndQuietFor > settings.stopDelay {
            stop("call-ended", decision: localised("stopped — the call ended", "остановила — звонок кончился"))
        } else {
            lastDecision = mic.active ? localised("meeting in progress", "идёт встреча") : localised("quiet for \(Int(min(micIdleFor, farEndQuietFor)))s", "тихо уже \(Int(min(micIdleFor, farEndQuietFor))) с")
        }
    }
    private func stop(_ reason: String, decision: String) {
        lastDecision = decision
        stopRecording?(reason)
        (observedSession, currentEventEnd, micActiveSince, phase) = (nil, nil, nil, Self.backstopReasons.contains(reason) ? .standingDown(.backstop(reason)) : .watching)
    }
    nonisolated static func trailingQuiet(for reason: String, settings: Config.AutoRecordSettings) -> TimeInterval? {
        switch reason {
        case "call-ended": settings.stopDelay
        case "silence": settings.silenceStop
        case "calendar-event-ended": calendarEndQuiet
        default: nil
        }
    }
    nonisolated static func shouldDiscard(trigger: RecordingSession.Trigger, reason: String, duration: TimeInterval, settings: Config.AutoRecordSettings) -> Bool {
        guard trigger != .manual, let quiet = trailingQuiet(for: reason, settings: settings) else { return false }
        return duration - quiet < settings.minDuration
    }
}
