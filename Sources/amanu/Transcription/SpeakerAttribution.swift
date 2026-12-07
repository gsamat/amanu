import AVFoundation
import Foundation

enum SpeakerAttribution {
    private static let bucket: TimeInterval = 0.1, speechFloor: Float = 0.005
    private enum Side: String { case me, them }
    static func resolve(segments: [TranscriptSegment], mic: URL, micOffset: TimeInterval, system: URL, systemOffset: TimeInterval) -> [String]? {
        let sharedArchive = mic.standardizedFileURL == system.standardizedFileURL
        guard !segments.isEmpty,
              let micEnvelope = Envelope(url: mic, channel: sharedArchive ? 0 : nil),
              let systemEnvelope = Envelope(url: system, channel: sharedArchive ? 1 : nil) else { return nil }
        var sides: [Side?] = segments.map { segment in
            guard segment.end > segment.start else { return nil }
            let me = micEnvelope.level(from: segment.start - micOffset, to: segment.end - micOffset)
            let them = systemEnvelope.level(from: segment.start - systemOffset, to: segment.end - systemOffset)
            return me > 0 || them > 0 ? (me > them ? .me : .them) : nil
        }
        guard sides.contains(where: { $0 != nil }) else { return nil }
        var majority: [String: Int] = [:]
        for (segment, side) in zip(segments, sides) {
            if let side, let label = segment.speaker { majority[label, default: 0] += side == .me ? 1 : -1 }
        }
        let settled = majority.mapValues { $0 > 0 ? Side.me : .them }
        var previous: Side = .them
        for i in sides.indices {
            if let side = segments[i].speaker.flatMap({ settled[$0] }) ?? sides[i] {
                sides[i] = side
                previous = side
            } else {
                sides[i] = previous
            }
        }
        var labelsPerSide: [String: Set<String>] = [:]
        for (segment, side) in zip(segments, sides) {
            if let side, let label = segment.speaker { labelsPerSide[side.rawValue, default: []].insert(label) }
        }
        let suffixes = labelsPerSide.mapValues { labels -> [String: String] in
            let sorted = labels.sorted()
            return sorted.count > 1 ? Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($0.element, Self.suffix($0.offset)) }) : [:]
        }
        return zip(segments, sides).map { segment, side in
            let name = (side ?? .them).rawValue
            guard let label = segment.speaker, let suffix = suffixes[name]?[label] else { return name }
            return "\(name) \(suffix)"
        }
    }
    static func suffix(_ index: Int) -> String { index < 26 ? String(UnicodeScalar(UInt8(65 + index))) : String(index + 1) }
    private struct Envelope {
        private let buckets: [Float], reference: Float
        init?(url: URL, channel selectedChannel: Int? = nil) {
            guard FileManager.default.fileExists(atPath: url.path), let file = try? AVAudioFile(forReading: url), file.length > 0 else { return nil }
            let format = file.processingFormat, channelCount = Int(format.channelCount)
            if let selectedChannel, selectedChannel >= channelCount { return nil }
            let framesPerBucket = max(1, Int(format.sampleRate * SpeakerAttribution.bucket))
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(framesPerBucket * 10)) else { return nil }
            var out: [Float] = [], carrySquares: Float = 0, carryFrames = 0
            while true {
                buffer.frameLength = 0
                guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
                for frame in 0..<Int(buffer.frameLength) {
                    let sample = selectedChannel.map { channels[$0][frame] } ?? (0..<channelCount).reduce(Float(0)) { $0 + channels[$1][frame] } / Float(channelCount)
                    carrySquares += sample * sample
                    carryFrames += 1
                    if carryFrames == framesPerBucket {
                        out.append((carrySquares / Float(framesPerBucket)).squareRoot())
                        carrySquares = 0
                        carryFrames = 0
                    }
                }
            }
            if carryFrames > 0 { out.append((carrySquares / Float(carryFrames)).squareRoot()) }
            guard !out.isEmpty else { return nil }
            let sorted = out.sorted(), p90 = sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.9))]
            guard p90 > 0 else { return nil }
            buckets = out
            reference = p90
        }
        func level(from start: TimeInterval, to end: TimeInterval) -> Double {
            let first = max(0, Int(start / SpeakerAttribution.bucket)), last = min(buckets.count - 1, Int(end / SpeakerAttribution.bucket))
            guard first <= last, first < buckets.count else { return 0 }
            let sum = buckets[first...last].reduce(0.0) { $1 >= SpeakerAttribution.speechFloor ? $0 + Double($1) : $0 }
            return sum / Double(last - first + 1) / Double(reference)
        }
    }
}
