import Foundation

enum StartupAlert {
    static var title: String { localised("Amanu could not start", "Amanu не удалось запуститься") }

    static func body(for checks: [Check]) -> String {
        checks.compactMap { check in
            guard case .fail(let why) = check.status else { return nil }
            return check.explained ?? ("\(check.name): \(why)" + (check.remediation.map { "\n" + $0 } ?? ""))
        }.joined(separator: "\n\n")
    }
}
