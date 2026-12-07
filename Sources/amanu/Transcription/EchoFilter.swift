import Foundation

enum EchoFilter {
    private static let overlapPadMs = 400, containmentThreshold = 0.7, echoSpeakerMinimumSegments = 20, echoSpeakerMatchRatio = 0.8
    static func dropResidualEchoes(_ segments: [Transcript.Segment]) -> [Transcript.Segment] {
        typealias Token = (text: String, segment: Int, start: Int, end: Int)
        typealias Window = (key: String, start: Int, end: Int, positions: Range<Int>)
        func windows(_ tokens: [Token]) -> [Window] {
            guard tokens.count >= 5 else { return [] }
            return (0...(tokens.count - 5)).compactMap { i in
                let span = tokens[i..<(i + 5)]
                guard zip(span, span.dropFirst()).allSatisfy({ $1.start - $0.end <= 400 }) else { return nil }
                return (span.map { $0.text }.joined(separator: "\u{1f}"), span.map { $0.start }.min()!, span.map { $0.end }.max()!, i..<(i + 5))
            }
        }
        var bySpeaker: [String: [Token]] = [:], counts: [Int: Int] = [:]
        for (index, segment) in segments.enumerated() {
            let tokens = words(segment.text).map { (text: $0, segment: index, start: segment.start_ms, end: segment.end_ms) }
            counts[index] = tokens.count
            bySpeaker[segment.speaker, default: []] += tokens
        }
        var remote: [String: [Window]] = [:], longest = 0
        for (speaker, tokens) in bySpeaker where isSide(speaker, "them") {
            for window in windows(tokens) {
                remote[window.key, default: []].append(window)
                longest = max(longest, window.end - window.start)
            }
        }
        for key in remote.keys { remote[key]!.sort { $0.start < $1.start } }
        var removable: Set<Int> = []
        for (speaker, tokens) in bySpeaker where isSide(speaker, "me") {
            var matched: Set<Int> = []
            for window in windows(tokens) {
                guard let candidates = remote[window.key] else { continue }
                var lo = 0, hi = candidates.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if candidates[mid].start < window.start - longest - 400 { lo = mid + 1 } else { hi = mid }
                }
                for other in candidates[lo...] {
                    guard other.start <= window.end + 400 else { break }
                    let overlap = min(window.end, other.end) - max(window.start, other.start)
                    let union = max(window.end, other.end) - min(window.start, other.start)
                    if union > 0 && Double(overlap) / Double(union) >= 0.8 {
                        matched.formUnion(window.positions)
                        break
                    }
                }
            }
            var matchedCounts: [Int: Int] = [:]
            for position in matched { matchedCounts[tokens[position].segment, default: 0] += 1 }
            for (index, count) in matchedCounts where count == counts[index] && count > 0 { removable.insert(index) }
        }
        return segments.enumerated().compactMap { removable.contains($0.offset) ? nil : $0.element }
    }
    static func dropEchoes(_ segments: [Transcript.Segment]) -> [Transcript.Segment] {
        let them = segments.filter { isSide($0.speaker, "them") }
        guard !them.isEmpty else { return segments }
        let mic = segments.enumerated().compactMap { index, segment -> (index: Int, speaker: String, overlaps: Bool, directEcho: Bool, wordCount: Int)? in
            guard isSide(segment.speaker, "me") else { return nil }
            let overlapping = them.filter { min(segment.end_ms, $0.end_ms + overlapPadMs) > max(segment.start_ms, $0.start_ms - overlapPadMs) }
            return (index, segment.speaker, !overlapping.isEmpty, isEcho(segment, of: overlapping), words(segment.text).count)
        }
        let bySpeaker = Dictionary(grouping: mic.filter { $0.speaker != "me" && $0.wordCount > 2 }, by: \.speaker)
        let echoSpeakers = Set(bySpeaker.compactMap { speaker, evidence -> String? in
            evidence.count >= echoSpeakerMinimumSegments && Double(evidence.count(where: \.directEcho)) / Double(evidence.count) >= echoSpeakerMatchRatio ? speaker : nil
        })
        let dropped = Set(mic.compactMap { e in
            e.directEcho || (e.wordCount > 0 && e.wordCount <= 2 && e.overlaps && echoSpeakers.contains(e.speaker)) ? e.index : nil
        })
        return segments.enumerated().compactMap { dropped.contains($0.offset) ? nil : $0.element }
    }
    private static func isSide(_ speaker: String, _ side: String) -> Bool { speaker == side || speaker.hasPrefix("\(side) ") }
    private static func isEcho(_ me: Transcript.Segment, of overlapping: [Transcript.Segment]) -> Bool {
        guard !overlapping.isEmpty else { return false }
        let meWords = words(me.text)
        guard !meWords.isEmpty else { return false }
        let contained = Double(subsequenceLength(of: meWords, in: overlapping.flatMap { words($0.text) })) / Double(meWords.count)
        return meWords.count <= 2 ? contained == 1.0 : contained >= containmentThreshold
    }
    private static func words(_ text: String) -> [String] { text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "'" || $0 == " " }.split(separator: " ").map(String.init) }
    private static func subsequenceLength(of a: [String], in b: [String]) -> Int {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        var prev = [Int](repeating: 0, count: b.count + 1), curr = prev
        for i in 1...a.count {
            for j in 1...b.count { curr[j] = a[i - 1] == b[j - 1] ? prev[j - 1] + 1 : max(prev[j], curr[j - 1]) }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }
}
