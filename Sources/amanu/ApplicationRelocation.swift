import AppKit
import Foundation

enum ApplicationRelocation {
    static func shouldOfferMove(bundleURL: URL?, volumeIsReadOnly: Bool) -> Bool {
        bundleURL?.pathExtension == "app" && volumeIsReadOnly
    }

    static func supportsPersistentFeatures(bundleURL: URL?, volumeIsReadOnly: Bool) -> Bool {
        bundleURL?.pathExtension == "app" && !volumeIsReadOnly
    }

    static func volumeIsReadOnly(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
    }

    static func install(
        from source: URL,
        in applications: URL = URL(fileURLWithPath: "/Applications", isDirectory: true),
        fileManager: FileManager = .default
    ) throws -> URL {
        let destination = applications.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        let staging = applications.appendingPathComponent(".\(source.deletingPathExtension().lastPathComponent).installing-\(UUID().uuidString).app", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }

        try fileManager.copyItem(at: source, to: staging)
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: destination)
        }
        return destination
    }

    @MainActor
    static func offerMoveIfNeeded(bundleURL: URL? = Runtime.bundleURL) -> Bool {
        guard let bundleURL, shouldOfferMove(bundleURL: bundleURL, volumeIsReadOnly: volumeIsReadOnly(at: bundleURL)) else { return false }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = localised("Move Amanu to Applications?", "Переместить Amanu в «Программы»?")
        alert.informativeText = localised(
            "Amanu is running from the disk image. Move it first so Start at Login and automatic updates keep working after the image is ejected.",
            "Amanu запущена с образа диска. Сначала переместите её, чтобы автозапуск и автообновления работали после извлечения образа.")
        alert.addButton(withTitle: localised("Move to Applications", "Переместить в «Программы»"))
        alert.addButton(withTitle: localised("Not Now", "Не сейчас"))
        guard alert.runModal() == .alertFirstButtonReturn else { return false }

        do {
            let installed = try install(from: bundleURL)
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.createsNewApplicationInstance = true
            guard Runtime.openApplication(at: installed, configuration: config) else {
                throw NSError(
                    domain: "me.samat.amanu.install",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: localised("The installed copy could not be opened.", "Не удалось запустить установленную копию.")])
            }
            return true
        } catch {
            let failure = NSAlert()
            failure.alertStyle = .warning
            failure.messageText = localised("Amanu couldn't be moved", "Не удалось переместить Amanu")
            failure.informativeText = error.localizedDescription
            failure.addButton(withTitle: "OK")
            failure.runModal()
            return false
        }
    }
}
