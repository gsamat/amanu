import AppKit

enum MediaImportPresentation {
    struct Copy: Equatable { let label: String, fraction: Double? }

    static func progress(_ update: MediaImportCoordinator.Update) -> Copy {
        let place = localised("\(update.index) of \(update.total)", "\(update.index) из \(update.total)")
        let stage = update.stage == .checking ? localised("checking", "проверка") : localised("converting", "конвертация")
        return Copy(label: localised("Importing ", "Импорт ") + place + " · " + update.source.lastPathComponent + " · " + stage, fraction: update.fraction)
    }

    static func finished(_ result: MediaImportCoordinator.Result) -> Copy {
        if result.cancelled { return Copy(label: localised("Import cancelled", "Импорт остановлен"), fraction: nil) }
        var parts = [localised("Imported \(result.imported.count)", "Импортировано: \(result.imported.count)")]
        if !result.duplicates.isEmpty { parts.append(localised("\(result.duplicates.count) already here", "уже было: \(result.duplicates.count)")) }
        if let first = result.failures.first {
            parts.append(localised("\(result.failures.count) failed", "ошибок: \(result.failures.count)"))
            let detail = first.source.lastPathComponent + ": " + first.message
            parts.append(result.failures.count == 1 ? detail : detail + localised(" (+\(result.failures.count - 1) more)", " (+ещё \(result.failures.count - 1))"))
        }
        return Copy(label: parts.joined(separator: " · "), fraction: 1)
    }
}

@MainActor final class MediaImportStatusView: NSStackView {
    var onCancel: (() -> Void)?
    private let label = NSTextField(labelWithString: ""), bar = NSProgressIndicator(), cancel = NSButton(title: localised("Cancel", "Остановить"), target: nil, action: nil)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .horizontal
        alignment = .centerY
        spacing = 8
        identifier = NSUserInterfaceItemIdentifier("media-import-progress")
        isHidden = true
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bar.style = .bar
        bar.controlSize = .small
        bar.minValue = 0
        bar.maxValue = 1
        bar.widthAnchor.constraint(equalToConstant: 86).isActive = true
        cancel.bezelStyle = .inline
        cancel.controlSize = .small
        cancel.target = self
        cancel.action = #selector(cancelClicked)
        [label, bar, cancel].forEach(addArrangedSubview)
    }

    required init?(coder: NSCoder) { fatalError("not used") }
    func update(_ update: MediaImportCoordinator.Update) { apply(MediaImportPresentation.progress(update), active: true) }
    func finish(_ result: MediaImportCoordinator.Result) { apply(MediaImportPresentation.finished(result), active: false) }

    private func apply(_ copy: MediaImportPresentation.Copy, active: Bool) {
        isHidden = false
        label.stringValue = copy.label
        cancel.isHidden = !active
        if active { bar.isHidden = false }
        if let fraction = copy.fraction {
            bar.isIndeterminate = false
            bar.doubleValue = fraction
            bar.stopAnimation(nil)
        } else if active {
            bar.isIndeterminate = true
            bar.startAnimation(nil)
        } else {
            bar.stopAnimation(nil)
            bar.isHidden = true
        }
    }

    @objc private func cancelClicked() { onCancel?() }
}

@MainActor final class MediaDropView: NSView {
    var onFiles: (([URL]) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([.fileURL])
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }
    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let accepted = !fileURLs(from: sender.draggingPasteboard).isEmpty
        if accepted { effectiveAppearance.performAsCurrentDrawingAppearance { layer?.borderColor = NSColor.controlAccentColor.cgColor } } else { layer?.borderColor = nil }
        layer?.borderWidth = accepted ? 2 : 0
        return accepted ? .copy : []
    }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { layer?.borderWidth = 0 }
    override func draggingEnded(_ sender: any NSDraggingInfo) { layer?.borderWidth = 0 }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        layer?.borderWidth = 0
        let urls = fileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty else { return false }
        onFiles?(urls)
        return true
    }
    private func fileURLs(from pasteboard: NSPasteboard) -> [URL] {
        (pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []).filter { !$0.hasDirectoryPath }
    }
}
