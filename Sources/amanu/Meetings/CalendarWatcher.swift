import EventKit
import Foundation

/// Reads the local calendars for two things: a real name for the session
/// folder instead of a bare timestamp, and a second, independent trigger for
/// automatic recording.
///
/// Opt-in (`auto_record.calendar`), because it costs a permission prompt and
/// because a calendar is only a good meeting signal if yours is accurate. The
/// mic-activity trigger needs no permission and no accurate calendar, so it
/// stays the default of the two.
@MainActor
final class CalendarWatcher {
    struct Meeting {
        let id: String
        let title: String
        let start: Date
        let end: Date
        let attendees: [String]
        /// Conference link or location, whichever the event carries — kept so
        /// the recording folder can say where the call actually happened.
        let link: String?
        /// True when the event has other people or a conference link — the
        /// difference between a meeting and "dentist, 15:00".
        let looksLikeCall: Bool
        var acceptedByCurrentUser: Bool = false
        var declinedByCurrentUser: Bool = false
        var isConfirmed: Bool = false
    }

    private let store: EKEventStore
    private(set) var authorized: Bool
    /// When a call ends a couple of minutes early and the next back-to-back
    /// call joins ahead of its slot, a fresh mic-triggered recording hands off
    /// to the upcoming call within this window.
    static let earlyHandoffWindow: TimeInterval = 3 * 60

    init(store: EKEventStore = EKEventStore(), authorized: Bool = false) {
        self.store = store
        self.authorized = authorized
    }

    /// Record a grant made elsewhere in this process (such as the Setup or
    /// Settings window), since EventKit's cached `authorizationStatus` stays
    /// `notDetermined` until relaunch.
    func markAuthorized() {
        authorized = true
    }

    /// Ask once, at startup, and only when the calendar trigger is enabled.
    /// Denial is not an error: the mic trigger carries on alone.
    func requestAccess() async {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            authorized = true
        case .notDetermined:
            authorized = (try? await store.requestFullAccessToEvents()) ?? false
            if !authorized {
                FileHandle.standardError.write(Data(
                    "calendar access denied — auto-record falls back to mic activity only\n".utf8
                ))
            }
        default:
            authorized = false
            FileHandle.standardError.write(Data(
                "calendar access not granted — sessions will be named by time\n".utf8
            ))
        }
    }

    /// Meetings that started within the last `window` seconds (or are about to,
    /// by up to 30s — calendar clocks and wall clocks disagree slightly) and
    /// look like calls. The auto-record trigger.
    func justStarted(now: Date, window: TimeInterval) -> [Meeting] {
        meetings(around: now, slack: window).filter {
            let sinceStart = now.timeIntervalSince($0.start)
            return sinceStart >= -30 && sinceStart <= window && $0.looksLikeCall
        }
    }

    /// The event that best describes a recording started at `date` — used to
    /// name the session folder even when the recording began some other way.
    /// Prefers an active call over an upcoming one and ignores events that have
    /// already ended.
    func bestMatch(for date: Date, isHandled: (Meeting) -> Bool = { _ in false }) -> Meeting? {
        let candidates = meetings(around: date, slack: 8 * 60)
        return Self.bestMatch(in: candidates, for: date, isHandled: isHandled)
    }

    static func bestMatch(
        in candidates: [Meeting],
        for date: Date,
        isHandled: (Meeting) -> Bool = { _ in false }
    ) -> Meeting? {
        func ranksBefore(_ lhs: Meeting, _ rhs: Meeting) -> Bool {
            if lhs.looksLikeCall != rhs.looksLikeCall { return lhs.looksLikeCall }
            if lhs.declinedByCurrentUser != rhs.declinedByCurrentUser {
                return !lhs.declinedByCurrentUser
            }
            let lhsActive = lhs.start <= date
            let rhsActive = rhs.start <= date
            if lhsActive != rhsActive { return lhsActive }
            if lhs.start != rhs.start {
                return lhsActive ? lhs.start > rhs.start : lhs.start < rhs.start
            }
            if lhs.acceptedByCurrentUser != rhs.acceptedByCurrentUser {
                return lhs.acceptedByCurrentUser
            }
            return lhs.isConfirmed && !rhs.isConfirmed
        }

        // The ±8 min query intentionally catches events near the boundary, which
        // includes recently ended calls; an ended call must never name a new
        // recording that started after its slot closed.
        let eligible = candidates.filter { $0.end > date }
        guard let primary = eligible.min(by: ranksBefore) else { return nil }
        guard primary.looksLikeCall, primary.start <= date, isHandled(primary) else {
            return primary
        }

        // The active call was already recorded (or manually stopped), so a
        // fresh recording starting right before the next back-to-back slot is
        // almost certainly the next call joining early. Keep `primary` as the
        // fallback when no upcoming slot is imminent (e.g. a reconnect).
        let deadline = date.addingTimeInterval(earlyHandoffWindow)
        return eligible
            .filter {
                $0.looksLikeCall
                    && !$0.declinedByCurrentUser
                    && $0.start >= primary.end
                    && $0.start <= deadline
                    && !isHandled($0)
            }
            .min(by: ranksBefore) ?? primary
    }

    // MARK: -

    private func meetings(around date: Date, slack: TimeInterval) -> [Meeting] {
        if !authorized, EKEventStore.authorizationStatus(for: .event) == .fullAccess {
            authorized = true
        }
        guard authorized else { return [] }
        let excluded = Config.excludedCalendarIDs()
        let calendars = store.calendars(for: .event).filter {
            !excluded.contains($0.calendarIdentifier)
        }
        guard !calendars.isEmpty else { return [] }

        let predicate = store.predicateForEvents(
            withStart: date.addingTimeInterval(-slack),
            end: date.addingTimeInterval(slack),
            calendars: calendars
        )
        return store.events(matching: predicate)
            .filter { !$0.isAllDay && $0.status != .canceled }
            .map(Self.convert)
            .sorted { $0.start < $1.start }
    }

    private static func convert(_ event: EKEvent) -> Meeting {
        let participants = event.attendees ?? []
        let attendees = participants.compactMap { participant -> String? in
            participant.name
                ?? participant.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
        }
        let haystack = [
            event.location ?? "",
            event.url?.absoluteString ?? "",
            event.hasNotes ? (event.notes ?? "") : "",
        ].joined(separator: " ").lowercased()

        // The link is worth keeping verbatim; the notes are not — they are as
        // often a wall of boilerplate or something private as they are useful.
        let link = [event.url?.absoluteString, event.location]
            .compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

        return Meeting(
            id: event.eventIdentifier ?? UUID().uuidString,
            title: event.title ?? "meeting",
            start: event.startDate,
            end: event.endDate,
            attendees: attendees,
            link: link,
            // Self counts as an attendee, so "other people" means more than one.
            looksLikeCall: attendees.count > 1
                || Self.conferenceMarkers.contains { haystack.contains($0) },
            acceptedByCurrentUser: participants.contains {
                $0.isCurrentUser && $0.participantStatus == .accepted
            },
            declinedByCurrentUser: participants.contains {
                $0.isCurrentUser && $0.participantStatus == .declined
            },
            isConfirmed: event.status == .confirmed
        )
    }

    /// Substrings that mean "there's a call link in here". Kept broad rather
    /// than clever: a missed marker only costs the calendar trigger for that
    /// event, and the mic trigger still catches the meeting.
    private static let conferenceMarkers = [
        "zoom.us", "meet.google.com", "teams.microsoft", "teams.live", "whereby.com",
        "webex.com", "jitsi", "around.co", "gather.town", "huddle", "discord.gg",
        "telemost", "yandex.ru/telemost", "ktalk", "contour.ru", "salutejazz", "vkmeet",
    ]
}
