import EventKit
import Foundation

@MainActor
final class CalendarWatcher {
    struct Meeting {
        let id: String
        let title: String
        let start: Date
        let end: Date
        let attendees: [String]
        let link: String?
        let looksLikeCall: Bool
    }

    private let store: EKEventStore
    private(set) var authorized: Bool

    init(store: EKEventStore = EKEventStore(), authorized: Bool = false) {
        self.store = store
        self.authorized = authorized
    }

    func markAuthorized() { authorized = true }

    func requestAccess() async {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess:
            authorized = true
        case .notDetermined:
            authorized = (try? await store.requestFullAccessToEvents()) ?? false
            if !authorized {
                FileHandle.standardError.write(Data("calendar access denied — auto-record falls back to mic activity only\n".utf8))
            }
        default:
            authorized = false
            FileHandle.standardError.write(Data("calendar access not granted — sessions will be named by time\n".utf8))
        }
    }

    func justStarted(now: Date, window: TimeInterval) -> [Meeting] {
        meetings(around: now, slack: window).filter {
            let sinceStart = now.timeIntervalSince($0.start)
            return sinceStart >= -30 && sinceStart <= window && $0.looksLikeCall
        }
    }

    func bestMatch(for date: Date) -> Meeting? {
        let candidates = meetings(around: date, slack: 8 * 60)
        return candidates.first(where: \.looksLikeCall) ?? candidates.first
    }

    private func meetings(around date: Date, slack: TimeInterval) -> [Meeting] {
        if !authorized, EKEventStore.authorizationStatus(for: .event) == .fullAccess { authorized = true }
        guard authorized else { return [] }
        let excluded = Config.excludedCalendarIDs()
        let calendars = store.calendars(for: .event).filter { !excluded.contains($0.calendarIdentifier) }
        guard !calendars.isEmpty else { return [] }
        let predicate = store.predicateForEvents(withStart: date.addingTimeInterval(-slack), end: date.addingTimeInterval(slack), calendars: calendars)
        return store.events(matching: predicate)
            .filter { !$0.isAllDay && $0.status != .canceled }
            .map(Self.convert)
            .sorted { $0.start < $1.start }
    }

    private static func convert(_ event: EKEvent) -> Meeting {
        let attendees = (event.attendees ?? []).compactMap { $0.name ?? $0.url.absoluteString.replacingOccurrences(of: "mailto:", with: "") }
        let haystack = [event.location ?? "", event.url?.absoluteString ?? "", event.hasNotes ? (event.notes ?? "") : ""].joined(separator: " ").lowercased()
        let link = [event.url?.absoluteString, event.location].compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        return Meeting(
            id: event.eventIdentifier ?? UUID().uuidString,
            title: event.title ?? "meeting",
            start: event.startDate,
            end: event.endDate,
            attendees: attendees,
            link: link,
            looksLikeCall: attendees.count > 1 || Self.conferenceMarkers.contains { haystack.contains($0) })
    }

    private static let conferenceMarkers = [
        "zoom.us", "meet.google.com", "teams.microsoft", "teams.live", "whereby.com",
        "webex.com", "jitsi", "around.co", "gather.town", "huddle", "discord.gg",
        "telemost", "yandex.ru/telemost", "ktalk", "contour.ru", "salutejazz", "vkmeet",
    ]
}
