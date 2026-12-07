import ArgumentParser
import Foundation

struct AnalyticsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "analytics",
        abstract: "Show or change what amanu reports about how it is used."
    )

    @Argument(help: "`on` or `off`. Omit to print the current state.")
    var state: String?

    func run() throws {
        if state != nil, let reason = Config.unreadableReason {
            throw ValidationError("\(Config.path.path) can't be read (\(reason)), so nothing can be saved in it. Fix it or move it aside, then run this again. Until then analytics is off.")
        }
        if let state {
            switch state.lowercased() {
            case "on": Config.update(path: ["analytics"], value: nil)
            case "off":
                Config.update(path: ["analytics"], value: false)
                try? FileManager.default.removeItem(at: AnalyticsSink.defaultStore)
            default: throw ValidationError("say `on` or `off`.")
            }
        }

        let on = AnalyticsIdentity.isEnabled()
        if on { Analytics.start(surface: .cli) }
        defer { if on { Analytics.flushOnExit() } }

        var lines = [on ? "analytics: on" : "analytics: off"]
        if on {
            lines += ["identifier: \(AnalyticsIdentity.identifier())", "sent to:    \(AnalyticsSink.Endpoint.url.absoluteString)"]
        }
        lines += [
            "",
            "Every event and property is listed in docs/analytics.md.",
            "Recordings, transcripts, summaries and their names are never sent,",
            "and no address is stored at the other end.",
        ]
        if on {
            lines += ["", "To be forgotten there, quote the identifier above.", "To forget it here:  rm ~/.config/amanu/analytics*.json"]
        }
        print(lines.joined(separator: "\n"))
    }
}
