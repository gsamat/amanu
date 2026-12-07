import Foundation

enum MicActivityMonitor {
    private static let alwaysIgnored: Set<String> = [
        "com.apple.VoiceMemos", "com.apple.assistantd", "com.apple.Siri",
        "com.apple.speech.SpeechRecognitionCore.speechrecognitiond",
        "com.apple.SpeechRecognitionCore.speechrecognitiond", "com.prakashjoshipax.VoiceInk",
    ]

    static let defaultCallApps: [String] = [
        "us.zoom.xos", "com.microsoft.teams", "com.microsoft.SkypeForBusiness", "com.skype.skype",
        "com.cisco.webexmeetingsapp", "com.webex.meetingmanager", "Cisco-Systems.Spark",
        "com.tinyspeck.slackmacgap", "ru.yandex.desktop.telemost", "ru.unlimitedtech.express.desktop",
        "kontur.talk", "vc.dion.desktop",
        "ru.keepcoder.Telegram", "com.tdesktop.Telegram", "net.whatsapp.WhatsApp",
        "org.whispersystems.signal-desktop", "com.viber.osx", "jp.naver.line.mac",
        "com.tencent.xinWeChat", "com.apple.FaceTime", "com.apple.mobilephone",
        "com.apple.avconferenced", "avconferenced", "com.hnc.Discord",
        "com.google.Chrome", "com.google.Chrome.helper", "org.mozilla.firefox", "com.apple.Safari",
        "com.apple.WebKit.GPU", "company.thebrowser.Browser", "com.brave.Browser",
        "com.microsoft.edgemac", "com.operasoftware.Opera", "com.vivaldi.Vivaldi",
        "org.chromium.Chromium", "ru.yandex.desktop.yandex-browser", "com.duckduckgo.macos.browser",
        "com.kagi.kagimacOS", "app.zen-browser.zen", "company.thebrowser.dia", "ai.perplexity.comet",
    ]

    struct Result {
        var active: Bool
        var names: [String]
        var families: [String]
        var allHolders: [String]
    }

    static func check(callApps: [String], ignoring: [String] = []) -> Result {
        guard let processes = AudioProcesses.all() else {
            return Result(active: false, names: [], families: [], allHolders: [])
        }
        return evaluate(processes: processes, callApps: callApps, ignoring: ignoring)
    }

    static func evaluate(processes: [AudioProcesses.Process], callApps: [String], ignoring: [String] = []) -> Result {
        let holders = processes.filter(\.runningInput)
        var names: [String] = []
        var families: [String] = []
        for holder in holders {
            if alwaysIgnored.contains(holder.bundleID) || ignoring.contains(holder.bundleID) || ignoring.contains(holder.name) { continue }
            if !callApps.isEmpty && !AudioProcesses.belongs(holder, to: callApps) { continue }
            names.append(holder.name)
            if let family = AudioProcesses.family(of: holder, knownApps: callApps), !families.contains(family) {
                families.append(family)
            }
        }
        return Result(active: !names.isEmpty, names: names, families: families, allHolders: holders.map(\.name))
    }
}
