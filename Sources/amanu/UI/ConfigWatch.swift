import AppKit
import Foundation

@MainActor
enum ConfigWatch {
    static func observe(_ redraw: @escaping @MainActor () -> Void) -> Token {
        Token(NotificationCenter.default.addObserver(forName: Config.didChange, object: nil, queue: nil) { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated { redraw() }
            } else {
                DispatchQueue.main.async { redraw() }
            }
        })
    }

    final class DiskWatch: @unchecked Sendable {
        private let lock = NSLock()
        private var fingerprint: String?
        private var timer: Timer?
        private var observer: NSObjectProtocol?
        private let file: URL
        private let center: NotificationCenter

        init(file: URL = Config.path, every interval: TimeInterval? = 2, center: NotificationCenter = .default) {
            self.file = file
            self.center = center
            fingerprint = Self.fingerprint(of: file)
            observer = center.addObserver(forName: Config.didChange, object: nil, queue: nil) { [weak self] _ in self?.remember() }
            if let interval {
                timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in self?.check() }
            }
        }

        func check() {
            let now = Self.fingerprint(of: file)
            let changed = lock.withLock {
                let diff = now != fingerprint
                fingerprint = now
                return diff
            }
            if changed { center.post(name: Config.didChange, object: nil) }
        }

        private func remember() {
            let now = Self.fingerprint(of: file)
            lock.withLock { fingerprint = now }
        }

        private static func fingerprint(of file: URL) -> String? {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return "\(modified)/\(attributes[.size] as? Int ?? 0)/\(attributes[.systemFileNumber] as? Int ?? 0)"
        }

        deinit {
            timer?.invalidate()
            if let observer { center.removeObserver(observer) }
        }
    }

    final class Token {
        private let observer: NSObjectProtocol
        init(_ observer: NSObjectProtocol) { self.observer = observer }
        deinit { NotificationCenter.default.removeObserver(observer) }
    }
}
