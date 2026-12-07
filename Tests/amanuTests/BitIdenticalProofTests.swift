import AppKit
import AVFoundation
import ArgumentParser
import CryptoKit
import Foundation
import Testing

@testable import amanu

@Suite("Bit-identical output proof against unmodified master")
struct BitIdenticalProofTests {
    private static func sha256(_ string: String) -> String {
        sha256(Data(string.utf8))
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func canonicalArtifacts() throws -> [(String, String)] {
        var out: [(String, String)] = []

        // 1. Transcript rendering: markdown + json + txt/srt/vtt across engines & speaker names
        let names = SpeakerNames(speakers: [
            "them A": .init(name: "Fyodor", source: .model),
            "them B": .init(name: "Maria", source: .manual),
        ])
        let segments: [Transcript.Segment] = [
            .init(speaker: "me", start_ms: 0, end_ms: 1200, text: "Hello everyone."),
            .init(speaker: "them A", start_ms: 1400, end_ms: 2100, text: "Let's check"),
            .init(speaker: "them A", start_ms: 2300, end_ms: 3500, text: "the release."),
            .init(speaker: "them A", start_ms: 3600, end_ms: 3900, text: ", right?"),
            .init(speaker: "them B", start_ms: 3_661_000, end_ms: 3_665_500, text: "Agreed!"),
        ]
        for engine in ["parakeet", "whisper", "assemblyai", "elevenlabs"] {
            let t = Transcript(engine: engine, model: "v3", created_at: "2026-08-20T11:20:00Z", segments: segments)
            out.append(("transcript.md.\(engine)", sha256(t.rendered(title: "Weekly sync", names: names))))
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            out.append(("transcript.json.\(engine)", sha256(try enc.encode(t.named(with: names)))))
        }
        let multi = Transcript(engine: "parakeet", model: "v3", created_at: "2026-08-20T11:20:00Z", segments: segments)
        let single = Transcript(engine: "parakeet", model: "v3", created_at: "2026-08-20T11:20:00Z", segments: [
            .init(speaker: "me", start_ms: 0, end_ms: 0, text: "Solo line one."),
            .init(speaker: "me", start_ms: 5000, end_ms: 7200, text: "   "),
            .init(speaker: "me", start_ms: 8000, end_ms: 9500, text: "Solo line two."),
        ])
        for format in TranscriptText.Format.allCases {
            out.append(("transcriptText.multi.\(format.rawValue)", sha256(TranscriptText.render(multi, as: format, names: names))))
            out.append(("transcriptText.single.\(format.rawValue)", sha256(TranscriptText.render(single, as: format))))
        }

        // 2. EchoFilter
        let echoSegments: [Transcript.Segment] = [
            .init(speaker: "them", start_ms: 1000, end_ms: 5000, text: "we should ship the release today and verify everything"),
            .init(speaker: "me", start_ms: 1100, end_ms: 4900, text: "we should ship the release today"),
            .init(speaker: "me", start_ms: 6000, end_ms: 8000, text: "completely original local reply here"),
        ]
        let filtered = EchoFilter.dropResidualEchoes(echoSegments)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        out.append(("echoFilter.residual", sha256(try enc.encode(filtered))))

        // 3. SummaryTemplate + MeetingLanguages
        out.append(("summaryTemplate.default", sha256(SummaryTemplate.default)))
        let langDump = MeetingLanguages.menu.map { "\($0.code)=\($0.name)" }.joined(separator: "\n")
        out.append(("meetingLanguages.menu", sha256(langDump)))

        // 4. SettingsSchema in EN and RU
        func dumpSchema() -> String {
            SettingsSchema.sections.map { section in
                let rows = section.entries.map { e in
                    let kindStr: String
                    switch e.kind {
                    case .toggle: kindStr = "toggle"
                    case .choice(let xs): kindStr = "choice(\(xs.joined(separator: ",")))"
                    case .number(let u): kindStr = "number(\(u))"
                    case .text: kindStr = "text"
                    case .multilineText: kindStr = "multilineText"
                    case .list: kindStr = "list"
                    }
                    return "\(e.path.joined(separator: "."))|\(e.label)|\(e.help)|\(kindStr)|\(e.defaultValue)|\(e.hasValueDefault)|\(e.needsRestart)|\(e.askedInSetup)"
                }.joined(separator: "\n")
                return "[\(section.title)]\n\(rows)"
            }.joined(separator: "\n\n")
        }
        let enSchema = InterfaceLanguage.$scoped.withValue(.english) { dumpSchema() }
        let ruSchema = InterfaceLanguage.$scoped.withValue(.russian) { dumpSchema() }
        out.append(("settingsSchema.en", sha256(enSchema)))
        out.append(("settingsSchema.ru", sha256(ruSchema)))

        // 5. TranscriptionLanguagePolicy matrix
        var policyLines: [String] = []
        for mode in [nil, "auto", "fixed", "bogus"] as [String?] {
            for lang in [nil, "en", "ru", "de"] as [String?] {
                for legacy in [nil, "ru"] as [String?] {
                    let p = TranscriptionLanguagePolicy.resolve(mode: mode, language: lang, legacyWhisperLanguage: legacy)
                    policyLines.append("\(mode ?? "nil")|\(lang ?? "nil")|\(legacy ?? "nil")=>\(p)")
                }
            }
        }
        out.append(("languagePolicy.matrix", sha256(policyLines.joined(separator: "\n"))))

        // 6. AudioFormats + AudioLevel + AudioMeter deterministic DSP
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 2, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 160)!
        buf.frameLength = 160
        for ch in 0..<2 {
            for i in 0..<160 {
                buf.floatChannelData![ch][i] = sin(Float(i) * 0.1 * Float(ch + 1)) * 0.5
            }
        }
        let peak = AudioLevel.peak(of: buf)!
        let silent = AudioLevel.silence(like: buf)!
        let silentPeak = AudioLevel.peak(of: silent)!
        let pcm = AudioFormats.pcmSettings(sampleRate: 48000, channels: 2)
        let pcmDump = pcm.keys.sorted().map { "\($0)=\(pcm[$0]!)" }.joined(separator: ",")
        var meter = AudioMeterReading()
        let t0 = ContinuousClock.now
        var meterCurve: [String] = []
        for (ms, p) in [(0, Float?(0.8)), (50, nil), (200, Float?(0.2)), (900, nil)] {
            meter.update(peak: p, at: t0.advanced(by: .milliseconds(ms)))
            meterCurve.append(String(format: "%.6f:%.6f", meter.level, meter.heldLevel))
        }
        out.append(("audio.dsp", sha256("\(peak)|\(silentPeak)|\(pcmDump)|\(meterCurve.joined(separator: ","))")))

        // 7. CLI help messages for root + every subcommand
        let subcommands: [(String, any ParsableCommand.Type)] = [
            ("root", Amanu.self), ("run", Run.self), ("setup", Setup.self), ("doctor", Doctor.self),
            ("install", Install.self), ("sessions", Sessions.self), ("format-transcripts", FormatTranscripts.self),
            ("process-session", ProcessSession.self), ("transcribe", TranscribeFile.self),
            ("record", Record.self), ("analytics", AnalyticsCommand.self),
        ]
        let cliDump = subcommands.map { name, cmd in
            "===\(name)===\n" + cmd.helpMessage(columns: 80)
        }.joined(separator: "\n")
        out.append(("cli.help", sha256(cliDump)))

        // 8. SetupProgress matrix in EN & RU
        func dumpSetupProgress() -> String {
            var rows: [String] = []
            let machines: [SetupProgress.Machine] = [
                .init(loginItem: .notRegistered, microphone: .notAsked, systemAudio: nil, missingLocalModel: "parakeet", liveModelWanted: true, liveModelReady: false, summaryToolMissing: true),
                .init(loginItem: .enabled, microphone: .granted, systemAudio: .heard, missingLocalModel: nil, liveModelWanted: false, liveModelReady: false, summaryToolMissing: false),
                .init(loginItem: .enabled, microphone: .denied, systemAudio: .silent, missingLocalModel: "whisper", localModelDownloading: true, liveModelWanted: true, liveModelReady: false, liveModelDownloading: true, summaryToolMissing: false),
            ]
            for m in machines {
                let p = SetupProgress(m)
                rows.append("\(p.outstanding.map(\.described).joined(separator: ";"))|\(String(describing: p.next))|\(p.nextTitle)|\(p.sentence)|\(p.isDownloading)")
            }
            return rows.joined(separator: "\n")
        }
        out.append(("setupProgress.en", sha256(InterfaceLanguage.$scoped.withValue(.english) { dumpSetupProgress() })))
        out.append(("setupProgress.ru", sha256(InterfaceLanguage.$scoped.withValue(.russian) { dumpSetupProgress() })))

        return out
    }

    @Test("All canonical outputs match unmodified master SHA-256 bit-for-bit")
    @MainActor
    func verifyGoldenHashes() throws {
        var artifacts = try Self.canonicalArtifacts()

        // 9. MarkdownPreview (MainActor)
        let md = """
        # Heading 1
        ## Heading 2

        Paragraph with **bold**, *italic*, ~~strike~~, `code`, [safe](https://amanu.me), and [unsafe](file:///etc/passwd).

        - Item one
          1. Nested ordered one
          2. Nested ordered two
        - Item two

        > Quoted line

        ```
        let x = 1
        ```
        """
        let rendered = MarkdownPreview.render(md)
        var mdDump = rendered.string + "\n---RUNS---\n"
        rendered.enumerateAttributes(in: NSRange(location: 0, length: rendered.length)) { attrs, range, _ in
            let font = (attrs[.font] as? NSFont).map { "\($0.fontName)@\($0.pointSize)" } ?? "nil"
            let link = (attrs[.link] as? URL)?.absoluteString ?? "nil"
            let strike = attrs[.strikethroughStyle].map { "\($0)" } ?? "nil"
            let ps = (attrs[.paragraphStyle] as? NSParagraphStyle).map {
                "\($0.firstLineHeadIndent),\($0.headIndent),\($0.paragraphSpacing),\($0.paragraphSpacingBefore),\($0.lineSpacing)"
            } ?? "nil"
            mdDump += "\(range.location):\(range.length)|\(font)|\(link)|\(strike)|\(ps)\n"
        }
        artifacts.append(("markdownPreview", Self.sha256(mdDump)))

        for (name, actual) in artifacts {
            let expected = try #require(Self.masterGoldens[name], "Missing golden hash for \(name)")
            #expect(actual == expected, "Output drift in \(name): expected \(expected), got \(actual)")
        }
    }

    // Captured directly from unmodified master (76189ba) before shrinking Sources/.
    private static let masterGoldens: [String: String] = [
        "transcript.md.parakeet": "29b445f0e705f86b798c58c2766c77c95c037e18e3c59ee18d5d052d3978c03a",
        "transcript.json.parakeet": "2dfc87527252d9138edb18970d8ff0e3ff8963779bfa99e2c3057222decc6e45",
        "transcript.md.whisper": "8be1f61c397a13db003d76e2007221c15a53c0589f946cd0320c444f4ea7b294",
        "transcript.json.whisper": "730c6decc222217aaa7830fc1e33c5783dede1e89271f26d940cd09764de54e9",
        "transcript.md.assemblyai": "cb0e1a61d6030735f6a4bc8ff8f604ddd8bb9d34863f042c8eb9699fc90bc2ff",
        "transcript.json.assemblyai": "f27cd967ff8caea2b9605ace17a8a42ba772c71f8f916418f491baa161c644f9",
        "transcript.md.elevenlabs": "e036b313500250d6ec78288a1410d769852d0b44ea7d15d494c36e5e77b3ba07",
        "transcript.json.elevenlabs": "3927010416ebad540f81ed0bd24bb49087fbf8d73a4d77cdf6ea4740fb390955",
        "transcriptText.multi.txt": "f737c7db9cfb7561a31befe0fef8c08a42350d9ab0ba8934faecc50f97ed2264",
        "transcriptText.single.txt": "a127077dd25143ad046d5b212edd83207bfc11494d3e6d0a056cf22f1192014c",
        "transcriptText.multi.srt": "dcd5f2dae5863d9eb6c58ef82830bc48fef64229168a6f5f3cd082d2abde2e7c",
        "transcriptText.single.srt": "f2ba17639c097f7291b60540ae3e4ce5b0b00291be33d9b1a4357b5d009ef046",
        "transcriptText.multi.vtt": "4f2ed233c55ef12e2d690cb0cf01c9dc54cbb614bcb0a6fe9cae2cd252941bed",
        "transcriptText.single.vtt": "d1a76bb8d4cf5fbe839e4dad5547373f5f786941faa0f7142fea697a71ed8858",
        "echoFilter.residual": "29014f028fe22e06641955e05c4801ed4d6ea940edaf8d7fd9201ab56ddbf8ff",
        "summaryTemplate.default": "7dfaced923455c573818483f4f8a55572a56bc73be81cf45d2cdad1c1bf3201d",
        "meetingLanguages.menu": "6695863b01f0d3ad7535058f14cfb093fdd28e20ed915ba81cdf22a0907a101c",
        "settingsSchema.en": "1586b725912cfed5d467beb63d82daf8b66aab2c267c9952ea508e3a574b1c08",
        "settingsSchema.ru": "c9e03e91ec67e92f70ce69618a0e354e3dedbaf620413f8279209a91339862b2",
        "languagePolicy.matrix": "b48f02e9eb2904ca470d67b6105e0195986c0b4314684ef5711f1d9f25ce9c5f",
        "audio.dsp": "4c1970a6f74c9de261283f73b6c7826fa9dde9604866de857fde1a91563453db",
        "cli.help": "4a79a7b811290d1e40247bfd174b737dc2777c5120377f6887e2479ab4c9d760",
        "setupProgress.en": "81cc3ec50b7f3f174ec3f3a901a6f9a607665b7f403e34dbb47f13cf23e8ace8",
        "setupProgress.ru": "87ce56e45e3b9eef430065dc0b7d7bf294eb979396d0922e2cac64ecf0c8aac6",
        "markdownPreview": "34577ac27cd154dee1143e2e8b6ffcdcf06dfca87bdf3761788e7a48da7ea2a8",
    ]
}
