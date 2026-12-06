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
