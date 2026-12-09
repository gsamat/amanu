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
        let family = store.addMeeting("Family meeting", starting: now)
        let work = store.addMeeting("Work meeting", starting: now.addingTimeInterval(15))
        let watcher = CalendarWatcher(store: store, authorized: true)

        #expect(watcher.bestMatch(for: now)?.title == "Family meeting")
        #expect(watcher.justStarted(now: now, window: 180).map(\.title) ==
                ["Family meeting", "Work meeting"])

        try Home.current.writeConfig(["excluded_calendar_ids": [family.calendarIdentifier]])
        #expect(watcher.bestMatch(for: now)?.title == "Work meeting")
        #expect(watcher.justStarted(now: now, window: 180).map(\.title) == ["Work meeting"])

        try Home.current.writeConfig([
            "excluded_calendar_ids": [family.calendarIdentifier, work.calendarIdentifier],
        ])
        #expect(watcher.bestMatch(for: now) == nil)
        #expect(watcher.justStarted(now: now, window: 180).isEmpty)
    }

    @Test("Back-to-back recordings use their own calendar events", .freshHome)
    func backToBackRecordingsUseTheirOwnEvents() {
        let store = FixtureEventStore()
        let secondStart = Date(timeIntervalSinceReferenceDate: 0)
        let firstStart = secondStart.addingTimeInterval(-30 * 60)
        store.addMeeting("Test Call A", starting: firstStart)
        store.addMeeting("Test Call B", starting: secondStart)
        let watcher = CalendarWatcher(store: store, authorized: true)

        #expect(watcher.bestMatch(for: firstStart.addingTimeInterval(120))?.title == "Test Call A")
        #expect(watcher.bestMatch(for: secondStart)?.title == "Test Call B")
        #expect(watcher.bestMatch(for: secondStart.addingTimeInterval(120))?.title == "Test Call B")
    }

    @Test("The most recently started call wins while two calls are active", .freshHome)
    func overlappingCallsPreferTheLatestStart() {
        let store = FixtureEventStore()
        let now = Date(timeIntervalSinceReferenceDate: 0)
        store.addMeeting("First call", starting: now.addingTimeInterval(-10 * 60))
        store.addMeeting("Second call", starting: now.addingTimeInterval(-120))
        store.addMeeting("Upcoming call", starting: now.addingTimeInterval(60))
        let watcher = CalendarWatcher(store: store, authorized: true)

        #expect(watcher.bestMatch(for: now)?.title == "Second call")
    }

    @Test("An early recording can match an upcoming call but cannot reuse an ended call", .freshHome)
    func earlyRecordingsUseUpcomingCalls() {
        let store = FixtureEventStore()
        let now = Date(timeIntervalSinceReferenceDate: 0)
        store.addMeeting("Ended call", starting: now.addingTimeInterval(-32 * 60))
        store.addMeeting("Upcoming call", starting: now.addingTimeInterval(2 * 60))
        store.addMeeting("Later call", starting: now.addingTimeInterval(6 * 60))
        let watcher = CalendarWatcher(store: store, authorized: true)

        #expect(watcher.bestMatch(for: now)?.title == "Upcoming call")
    }

    @Test("An early handoff requires a handled active call and an unhandled next call")
    func earlyHandoffRespectsHandledOccurrences() {
        let nextStart = Date(timeIntervalSinceReferenceDate: 0)
        let first = FakeCalendar.meeting(id: "first", start: nextStart.addingTimeInterval(-30 * 60))
        let next = FakeCalendar.meeting(id: "next", start: nextStart)
        let now = nextStart.addingTimeInterval(-60)
        let candidates = [first, next]

        #expect(CalendarWatcher.bestMatch(in: candidates, for: now)?.id == first.id)
        #expect(CalendarWatcher.bestMatch(in: candidates, for: now, isHandled: { $0.id == first.id })?.id == next.id)
        #expect(CalendarWatcher.bestMatch(in: candidates, for: now, isHandled: { _ in true })?.id == first.id)
    }

    @Test("A recording with only an ended call nearby has no calendar match", .freshHome)
    func endedCallsLeaveTheCalendarMatchUnset() {
        let store = FixtureEventStore()
        let now = Date(timeIntervalSinceReferenceDate: 0)
        store.addMeeting("Ended call", starting: now.addingTimeInterval(-32 * 60))
        store.addMeeting("Outside the window", starting: now.addingTimeInterval(9 * 60))
        let watcher = CalendarWatcher(store: store, authorized: true)

        #expect(watcher.bestMatch(for: now) == nil)
    }

    @Test("Calls with the same start prefer acceptance, then confirmation, then the first call")
    func equalStartsUseAttendanceStatus() {
        let now = Date(timeIntervalSinceReferenceDate: 0)
        let first = CalendarWatcher.Meeting(
            id: "first", title: "First call", start: now, end: now.addingTimeInterval(30 * 60),
            attendees: [], link: nil, looksLikeCall: true)
        var confirmed = first
        confirmed.isConfirmed = true
        var accepted = first
        accepted.acceptedByCurrentUser = true

        #expect(CalendarWatcher.bestMatch(in: [first, confirmed], for: now)?.isConfirmed == true)
        #expect(CalendarWatcher.bestMatch(in: [confirmed, accepted], for: now)?.acceptedByCurrentUser == true)
        #expect(CalendarWatcher.bestMatch(in: [accepted, confirmed], for: now)?.acceptedByCurrentUser == true)

        let second = CalendarWatcher.Meeting(
            id: "second", title: "Second call", start: first.start, end: first.end,
            attendees: [], link: nil, looksLikeCall: true)
        #expect(CalendarWatcher.bestMatch(in: [first, second], for: now)?.id == first.id)
        #expect(CalendarWatcher.bestMatch(in: [second, first], for: now)?.id == second.id)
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
        private var queriedDates: Range<Date>?

        @discardableResult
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
            queriedDates = startDate..<endDate
            return NSPredicate(value: true)
        }

        override func events(matching predicate: NSPredicate) -> [EKEvent] {
            fixtureEvents.filter { event in
                let matchesCalendar = queriedCalendarIDs?.contains(event.calendar.calendarIdentifier) ?? true
                let overlapsQuery = queriedDates.map { event.startDate < $0.upperBound && event.endDate > $0.lowerBound }
                return matchesCalendar && (overlapsQuery ?? true)
            }
        }
    }
}
