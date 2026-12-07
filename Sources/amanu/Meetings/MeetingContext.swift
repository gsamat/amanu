import Foundation

struct MeetingContext {
    var title: String? = nil
    var app: String? = nil
    var appFamilies: [String] = []
    var attendees: [String] = []
    var link: String? = nil
    var scheduledStart: Date? = nil
    var scheduledEnd: Date? = nil

    static let empty = MeetingContext()

    var folderSuffix: String? {
        switch (Self.sanitize(title, limit: 60), Self.sanitize(app, limit: 24)) {
        case let (name?, app?): "\(name) (\(app))"
        case let (name?, nil): name
        case let (nil, app?): app
        case (nil, nil): nil
        }
    }

    var metaFields: [String: Any] {
        var fields: [String: Any] = [:]
        if let app { fields["app"] = app }
        var calendar: [String: Any] = [:]
        if let title { calendar["title"] = title }
        if !attendees.isEmpty { calendar["attendees"] = attendees }
        if let link { calendar["link"] = link }
        let iso = ISO8601DateFormatter()
        if let scheduledStart { calendar["scheduled_start"] = iso.string(from: scheduledStart) }
        if let scheduledEnd { calendar["scheduled_end"] = iso.string(from: scheduledEnd) }
        if !calendar.isEmpty { fields["calendar"] = calendar }
        return fields
    }

    private static func sanitize(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let cleaned = value
            .components(separatedBy: CharacterSet(charactersIn: "/:\\\n\r\t"))
            .joined(separator: " ")
            .components(separatedBy: .whitespaces)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !cleaned.isEmpty else { return nil }
        return cleaned.count > limit ? String(cleaned.prefix(limit)).trimmingCharacters(in: .whitespaces) : cleaned
    }
}

extension MeetingContext {
    init(meeting: CalendarWatcher.Meeting?, app: String?, appFamilies: [String] = []) {
        self.init(
            title: meeting?.title,
            app: (app?.isEmpty ?? true) ? nil : app,
            appFamilies: appFamilies,
            attendees: meeting?.attendees ?? [],
            link: meeting?.link,
            scheduledStart: meeting?.start,
            scheduledEnd: meeting?.end)
    }
}
