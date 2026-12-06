import AppKit
import EventKit

@MainActor
final class CalendarPicker: NSViewController {
    private let calendars: [(id: String, label: String)]
    private var checkboxes: [NSButton] = []
    private let hint = SetupLayout.detail("", lines: 0, width: 308)

    private static var explanation: String {
        localised(
            "Amanu uses checked calendars to match meetings and start recordings from events.",
            "Amanu использует отмеченные календари для подбора встреч и запуска записи по событиям.")
    }

    init(calendars: [EKCalendar]) {
        self.calendars = calendars.map { calendar in
            let source = calendar.source?.title ?? ""
            let label = source.isEmpty ? calendar.title : "\(calendar.title) — \(source)"
            return (id: calendar.calendarIdentifier, label: label)
        }.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let inset: CGFloat = 16
        let width = hint.preferredMaxLayoutWidth + 2 * inset
        let content: NSView
        if calendars.isEmpty {
            content = SetupLayout.detail(localised("No calendars available.", "Нет доступных календарей."))
        } else {
            hint.stringValue = Self.explanation
            content = SetupLayout.group([hint, calendarList()], spacing: 10)
        }
        content.translatesAutoresizingMaskIntoConstraints = false
        content.widthAnchor.constraint(equalToConstant: width - 2 * inset).isActive = true
        let size = NSSize(width: width, height: content.fittingSize.height + 2 * inset)
        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: inset),
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: inset),
        ])
        view = container
        preferredContentSize = size
    }

    private func calendarList() -> NSScrollView {
        let excluded = Config.excludedCalendarIDs()
        let list = FlippedStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6
        checkboxes = calendars.enumerated().map { index, calendar in
            let checkbox = NSButton(
                checkboxWithTitle: calendar.label, target: self, action: #selector(toggle(_:)))
            checkbox.tag = index
            checkbox.state = excluded.contains(calendar.id) ? .off : .on
            checkbox.toolTip = calendar.label
            (checkbox.cell as? NSButtonCell)?.lineBreakMode = .byTruncatingTail
            list.addArrangedSubview(checkbox)
            checkbox.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            return checkbox
        }
        let height = min(list.fittingSize.height, 240)
        let scroll = SetupLayout.scroller(around: list)
        scroll.heightAnchor.constraint(equalToConstant: height).isActive = true
        return scroll
    }

    @objc private func toggle(_ checkbox: NSButton) {
        let id = calendars[checkbox.tag].id
        var excluded = Config.excludedCalendarIDs()
        if checkbox.state == .on {
            excluded.remove(id)
        } else {
            excluded.insert(id)
        }
        let saved = Config.update(
            path: Config.Key.excludedCalendarIDs.path, value: excluded.isEmpty ? nil : excluded.sorted())
        if !saved { excluded = Config.excludedCalendarIDs() }
        for (calendar, checkbox) in zip(calendars, checkboxes) {
            checkbox.state = excluded.contains(calendar.id) ? .off : .on
        }
        hint.stringValue = saved ? Self.explanation : localised(
            "Couldn’t save calendar choices.", "Не удалось сохранить выбор календарей.")
    }
}
