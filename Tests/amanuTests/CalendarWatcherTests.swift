import AppKit
import EventKit
import Foundation
import Testing

@testable import amanu

@MainActor
struct CalendarWatcherTests {
    @Test("Calendar choices apply to matching and automatic recording on the next lookup",
          .freshHome)
    func excludedCalendarsAreSkipped() throws {
        let store = FixtureEventStore()
        let now = Date()
        let family = store.addMeeting("Family meeting", starting: now.addingTimeInterval(-60))
        let work = store.addMeeting("Work meeting", starting: now)
        let watcher = CalendarWatcher(store: store, authorized: true)

        // Work started more recently than Family, so it is the active match.
        #expect(watcher.bestMatch(for: now)?.title == "Work meeting")
        #expect(watcher.justStarted(now: now, window: 180).map(\.title) ==
                ["Family meeting", "Work meeting"])

        try Home.current.writeConfig(["excluded_calendar_ids": [work.calendarIdentifier]])
        #expect(watcher.bestMatch(for: now)?.title == "Family meeting")
        #expect(watcher.justStarted(now: now, window: 180).map(\.title) == ["Family meeting"])

        try Home.current.writeConfig([
            "excluded_calendar_ids": [family.calendarIdentifier, work.calendarIdentifier],
        ])
        #expect(watcher.bestMatch(for: now) == nil)
        #expect(watcher.justStarted(now: now, window: 180).isEmpty)
    }

    @Test("Back-to-back calls ignore the recently ended slot and match the active call")
    func backToBackPicksActiveOverEnded() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let callA = CalendarWatcher.Meeting(
            id: "a", title: "Call A",
            start: base, end: base.addingTimeInterval(30 * 60),
            attendees: ["me", "alice"], link: "https://zoom.us/j/1", looksLikeCall: true)
        let callB = CalendarWatcher.Meeting(
            id: "b", title: "Call B",
            start: base.addingTimeInterval(30 * 60), end: base.addingTimeInterval(60 * 60),
            attendees: ["me", "bob"], link: "https://zoom.us/j/2", looksLikeCall: true)

        // Two minutes into Call B: Call A still falls inside the ±8 min EventKit
        // query, yet must not win over the active call.
        let picked = CalendarWatcher.bestMatch(
            in: [callA, callB], for: base.addingTimeInterval(32 * 60))
        #expect(picked?.id == "b")

        // When only Call A existed and has already ended, it returns nil instead
        // of misnaming a new ad-hoc recording.
        let afterAOnly = CalendarWatcher.bestMatch(
            in: [callA], for: base.addingTimeInterval(32 * 60))
        #expect(afterAOnly == nil)
    }

    @Test("Handled active call hands off to an imminent back-to-back call within 3 minutes")
    func earlyHandoffToNextBackToBackCall() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let callA = CalendarWatcher.Meeting(
            id: "a", title: "Call A",
            start: base, end: base.addingTimeInterval(30 * 60),
            attendees: ["me", "alice"], link: "https://zoom.us/j/1", looksLikeCall: true)
        let callB = CalendarWatcher.Meeting(
            id: "b", title: "Call B",
            start: base.addingTimeInterval(30 * 60), end: base.addingTimeInterval(60 * 60),
            attendees: ["me", "bob"], link: "https://zoom.us/j/2", looksLikeCall: true)

        // 74 seconds early, Call A already handled → hand off to Call B.
        let early = CalendarWatcher.bestMatch(
            in: [callA, callB],
            for: base.addingTimeInterval(30 * 60 - 74),
            isHandled: { $0.id == "a" })
        #expect(early?.id == "b")

        // Exactly at the 3-minute boundary → hand off.
        let atBoundary = CalendarWatcher.bestMatch(
            in: [callA, callB],
            for: base.addingTimeInterval(30 * 60 - 180),
            isHandled: { $0.id == "a" })
        #expect(atBoundary?.id == "b")

        // 3m01s early → too far ahead, stay on Call A (e.g. a reconnect).
        let tooEarly = CalendarWatcher.bestMatch(
            in: [callA, callB],
            for: base.addingTimeInterval(30 * 60 - 181),
            isHandled: { $0.id == "a" })
        #expect(tooEarly?.id == "a")

        // If Call B was already handled too, fall back to Call A.
        let bothHandled = CalendarWatcher.bestMatch(
            in: [callA, callB],
            for: base.addingTimeInterval(30 * 60 - 60),
            isHandled: { _ in true })
        #expect(bothHandled?.id == "a")
    }

    @Test("Same-start ties prefer non-declined, accepted, then confirmed calls")
    func tieBreakingPrefersAcceptedAndNonDeclined() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let end = base.addingTimeInterval(30 * 60)
        let declined = CalendarWatcher.Meeting(
            id: "declined", title: "Declined", start: base, end: end,
            attendees: ["me", "a"], link: nil, looksLikeCall: true,
            declinedByCurrentUser: true, isConfirmed: true)
        let tentative = CalendarWatcher.Meeting(
            id: "tentative", title: "Tentative", start: base, end: end,
            attendees: ["me", "b"], link: nil, looksLikeCall: true)
        let confirmed = CalendarWatcher.Meeting(
            id: "confirmed", title: "Confirmed", start: base, end: end,
            attendees: ["me", "c"], link: nil, looksLikeCall: true,
            isConfirmed: true)
        let accepted = CalendarWatcher.Meeting(
            id: "accepted", title: "Accepted", start: base, end: end,
            attendees: ["me", "d"], link: nil, looksLikeCall: true,
            acceptedByCurrentUser: true)

        #expect(CalendarWatcher.bestMatch(in: [declined, tentative], for: base)?.id == "tentative")
        #expect(CalendarWatcher.bestMatch(in: [tentative, confirmed], for: base)?.id == "confirmed")
        #expect(CalendarWatcher.bestMatch(in: [confirmed, accepted], for: base)?.id == "accepted")
    }

    @Test("The picker saves a checkbox change and restores it when reopened", .freshHome)
    func pickerRemembersChoices() throws {
        let store = EKEventStore()
        let family = EKCalendar(for: .event, eventStore: store)
        family.title = "Family"
        let work = EKCalendar(for: .event, eventStore: store)
        work.title = "Work"

        let picker = CalendarPicker(calendars: [work, family])
        let checkbox = try #require(Self.checkbox("Family", in: picker.view))
        #expect(checkbox.state == .on)
        checkbox.performClick(nil)
        #expect(Config.raw()["excluded_calendar_ids"] as? [String] == [family.calendarIdentifier])

        let reopened = CalendarPicker(calendars: [work, family])
        let unchecked = try #require(Self.checkbox("Family", in: reopened.view))
        #expect(unchecked.state == .off)
        #expect(Self.checkbox("Work", in: reopened.view)?.state == .on)
        unchecked.performClick(nil)
        #expect(Config.raw()["excluded_calendar_ids"] == nil)
    }

    private static func checkbox(_ title: String, in root: NSView) -> NSButton? {
        if let button = root as? NSButton, button.title == title { return button }
        return root.subviews.lazy.compactMap { checkbox(title, in: $0) }.first
    }

    private final class FixtureEventStore: EKEventStore {
        private var fixtureEvents: [EKEvent] = []
        private var queriedCalendarIDs: Set<String>?

        func addMeeting(_ title: String, starting start: Date) -> EKCalendar {
            let calendar = EKCalendar(for: .event, eventStore: self)
            calendar.title = "Shared"
            let event = EKEvent(eventStore: self)
            event.calendar = calendar
            event.title = title
            event.startDate = start
            event.endDate = start.addingTimeInterval(1800)
            event.location = "https://zoom.us/j/example"
            fixtureEvents.append(event)
            return calendar
        }

        override func calendars(for entityType: EKEntityType) -> [EKCalendar] {
            fixtureEvents.map(\.calendar)
        }

        override func predicateForEvents(
            withStart startDate: Date, end endDate: Date, calendars: [EKCalendar]?
        ) -> NSPredicate {
            queriedCalendarIDs = calendars.map { Set($0.map(\.calendarIdentifier)) }
            return NSPredicate(value: true)
        }

        override func events(matching predicate: NSPredicate) -> [EKEvent] {
            guard let queriedCalendarIDs else { return fixtureEvents }
            return fixtureEvents.filter { queriedCalendarIDs.contains($0.calendar.calendarIdentifier) }
        }
    }
}
