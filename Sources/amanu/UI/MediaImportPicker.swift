import AppKit
import UniformTypeIdentifiers

@MainActor
enum MediaImportPicker {
    static func configure(_ panel: NSOpenPanel) {
        panel.title = localised("Import recordings", "Импорт записей")
        panel.prompt = localised("Import", "Импортировать")
        panel.message = localised("Choose one or more audio or video files.", "Выберите один или несколько аудио- или видеофайлов.")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .movie]
    }

    static func choose() -> [URL]? {
        let panel = NSOpenPanel()
        configure(panel)
        return panel.runModal() == .OK ? panel.urls : nil
    }
}
