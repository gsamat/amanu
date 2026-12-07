import Foundation

enum LiveTranscriptionLanguage {
    private static let prompts: [String: String] = [
        "ar": "ar-AR", "bg": "bg-BG", "cs": "cs-CZ", "da": "da-DK", "de": "de-DE", "en": "en-US", "es": "es-ES", "et": "et-EE",
        "fi": "fi-FI", "fr": "fr-FR", "hi": "hi-IN", "hr": "hr-HR", "hu": "hu-HU", "it": "it-IT", "ja": "ja-JP", "ko": "ko-KR",
        "lv": "lv-LV", "nl": "nl-NL", "no": "nb-NO", "pl": "pl-PL", "pt": "pt-PT", "ro": "ro-RO", "ru": "ru-RU", "sk": "sk-SK",
        "sv": "sv-SE", "tr": "tr-TR", "uk": "uk-UA", "vi": "vi-VN", "zh": "zh-CN",
    ]
    static func prompt(for configured: String?) -> String {
        guard let raw = configured?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return "auto" }
        return prompts.values.first { $0.caseInsensitiveCompare(raw) == .orderedSame } ?? prompts[raw.lowercased()] ?? "auto"
    }
}

struct LiveTranscriptState: Sendable {
    enum Speaker: String, Sendable, Hashable {
        case you, them
        var label: String { self == .you ? localised("You", "Вы") : localised("Them", "Они") }
    }
    struct Block: Sendable, Equatable {
        let speaker: Speaker
        var text: String
        let startMilliseconds: Int
        var isProvisional: Bool
    }
    enum Entry: Sendable, Equatable { case speech(Block), resumed }
    private(set) var entries: [Entry] = []
    private(set) var epoch = 0
    private(set) var isEnabled = false
    private var provisionalIndex: [Speaker: Int] = [:]
    @discardableResult
    mutating func beginRecording(enabled: Bool) -> Int {
        entries.removeAll(keepingCapacity: true)
        provisionalIndex.removeAll(keepingCapacity: true)
        epoch += 1
        isEnabled = enabled
        return epoch
    }
    @discardableResult
    mutating func setEnabled(_ enabled: Bool) -> Int {
        guard enabled != isEnabled else { return epoch }
        freezeProvisionalBlocks()
        epoch += 1
        isEnabled = enabled
        if enabled, entries.contains(where: { if case .speech = $0 { true } else { false } }) { entries.append(.resumed) }
        return epoch
    }
    mutating func applyPartial(speaker: Speaker, text: String, startMilliseconds: Int, epoch resultEpoch: Int) {
        guard isEnabled, resultEpoch == epoch else { return }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let index = provisionalIndex[speaker], entries.indices.contains(index), case .speech(var block) = entries[index] {
            block.text = text
            entries[index] = .speech(block)
            return
        }
        entries.append(.speech(Block(speaker: speaker, text: text, startMilliseconds: max(0, startMilliseconds), isProvisional: true)))
        provisionalIndex[speaker] = entries.index(before: entries.endIndex)
        orderCurrentEpochSpeech()
    }
    @discardableResult
    mutating func endSegment(speaker: Speaker, epoch resultEpoch: Int) -> Bool {
        guard isEnabled, resultEpoch == epoch, let index = provisionalIndex.removeValue(forKey: speaker), entries.indices.contains(index), case .speech(var block) = entries[index], block.isProvisional else { return false }
        block.isProvisional = false
        entries[index] = .speech(block)
        return true
    }
    mutating func finishRecording() {
        freezeProvisionalBlocks()
        isEnabled = false
        epoch += 1
    }
    mutating func invalidateActiveEpoch() {
        guard isEnabled else { return }
        freezeProvisionalBlocks()
        epoch += 1
    }
    private mutating func freezeProvisionalBlocks() {
        for index in entries.indices {
            guard case .speech(var block) = entries[index], block.isProvisional else { continue }
            block.isProvisional = false
            entries[index] = .speech(block)
        }
        provisionalIndex.removeAll(keepingCapacity: true)
    }
    private mutating func orderCurrentEpochSpeech() {
        let boundary = entries.lastIndex(where: { if case .resumed = $0 { true } else { false } }).map { $0 + 1 } ?? 0
        entries[boundary...].sort {
            guard case .speech(let a) = $0, case .speech(let b) = $1 else { return false }
            return a.startMilliseconds < b.startMilliseconds
        }
        provisionalIndex.removeAll(keepingCapacity: true)
        for index in entries.indices {
            if case .speech(let block) = entries[index], block.isProvisional { provisionalIndex[block.speaker] = index }
        }
    }
}

enum LiveEchoFilter {
    private static let maximumStartDelta = 4_000, maximumCombinedStartDelta = 60_000, minimumWords = 5, minimumAnchorWords = 3, minimumCoverage = 0.90
    static func visibleEntries(_ entries: [LiveTranscriptState.Entry]) -> [LiveTranscriptState.Entry] {
        var visible: [LiveTranscriptState.Entry] = [], epoch: [LiveTranscriptState.Entry] = []
        func flush() {
            let remote = epoch.compactMap { entry -> LiveTranscriptState.Block? in
                if case .speech(let block) = entry, block.speaker == .them { block } else { nil }
            }
            visible.append(contentsOf: epoch.filter { entry in
                guard case .speech(let block) = entry, block.speaker == .you else { return true }
                return !isEcho(block, of: remote)
            })
            epoch.removeAll(keepingCapacity: true)
        }
        for entry in entries {
            if case .resumed = entry {
                flush()
                visible.append(.resumed)
            } else {
                epoch.append(entry)
            }
        }
        flush()
        return visible
    }
    private static func isEcho(_ microphone: LiveTranscriptState.Block, of system: [LiveTranscriptState.Block]) -> Bool {
        let heard = words(microphone.text)
        guard heard.count >= minimumWords else { return false }
        let anchors = system.filter { block in
            (abs(microphone.startMilliseconds - block.startMilliseconds) <= maximumStartDelta || (microphone.isProvisional && block.isProvisional))
                && longestCommonSubsequence(heard, words(block.text)) >= minimumAnchorWords
        }
        let heardCharacters = Array(heard.joined())
        return anchors.contains { anchor in
            let played = system.filter { abs($0.startMilliseconds - anchor.startMilliseconds) <= maximumCombinedStartDelta }.flatMap { words($0.text) }
            let wordCoverage = Double(longestCommonSubsequence(heard, played)) / Double(heard.count)
            let characterCoverage = Double(longestCommonSubsequence(heardCharacters, Array(played.joined()))) / Double(heardCharacters.count)
            return max(wordCoverage, characterCoverage) >= minimumCoverage
        }
    }
    private static func words(_ text: String) -> [String] { text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init) }
    private static func longestCommonSubsequence<Element: Equatable>(_ lhs: [Element], _ rhs: [Element]) -> Int {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        var previous = Array(repeating: 0, count: rhs.count + 1)
        for left in lhs {
            var current = Array(repeating: 0, count: rhs.count + 1)
            for (index, right) in rhs.enumerated() { current[index + 1] = left == right ? previous[index] + 1 : max(previous[index + 1], current[index]) }
            previous = current
        }
        return previous[rhs.count]
    }
}

struct CumulativePartials: Sendable {
    private static let trailingMarks: Set<Character> = [",", ".", "!", "?", ";", ":", "…", "。", "、", "—", "–", "-"]
    private var latest: [LiveTranscriptState.Speaker: String] = [:], closed: [LiveTranscriptState.Speaker: String] = [:]
    mutating func text(from report: String, for speaker: LiveTranscriptState.Speaker) -> String? {
        latest[speaker] = report
        var rest = Substring(report)
        if let shown = closed[speaker], report.hasPrefix(shown) { rest = rest.dropFirst(shown.count) }
        while let first = rest.first, first.isWhitespace || Self.trailingMarks.contains(first) { rest = rest.dropFirst() }
        return rest.isEmpty ? nil : String(rest)
    }
    mutating func close(_ speaker: LiveTranscriptState.Speaker) { if let full = latest[speaker] { closed[speaker] = full } }
    mutating func finishCommit(_ speaker: LiveTranscriptState.Speaker) {
        closed.removeValue(forKey: speaker)
        latest.removeValue(forKey: speaker)
    }
    mutating func reset() {
        latest.removeAll(keepingCapacity: true)
        closed.removeAll(keepingCapacity: true)
    }
}
