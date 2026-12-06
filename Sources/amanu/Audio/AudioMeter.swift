import Foundation

/// Keeps the loudest packet between UI reads. The audio tap updates this
/// under its existing lock, without dispatching work or retaining the buffer.
struct AudioMeterPeak {
    private static let lifetime: Duration = .milliseconds(150)
    private var latest: (value: Float, time: ContinuousClock.Instant)?

    mutating func add(_ peak: Float, at now: ContinuousClock.Instant = .now) {
        guard peak.isFinite, peak > 0 else { return }
        if let latest, now - latest.time <= Self.lifetime, latest.value > peak { return }
        latest = (peak, now)
    }

    mutating func take(at now: ContinuousClock.Instant = .now) -> Float? {
        defer { latest = nil }
        guard let latest, now - latest.time <= Self.lifetime else { return nil }
        return latest.value
    }
}

/// Display ballistics for one track. React to new peaks immediately, let the
/// bars fall smoothly across gaps in packets, and retain a short peak marker.
struct AudioMeterReading {
    static let minimum = -48.0
    private static let releaseRate = 180.0
    private static let holdDuration: Duration = .milliseconds(650)

    private(set) var level = minimum
    private(set) var heldLevel = minimum
    private var updatedAt: ContinuousClock.Instant?
    private var holdUntil: ContinuousClock.Instant?

    mutating func update(peak: Float?, at now: ContinuousClock.Instant) {
        let input = Self.decibels(for: peak)
        let elapsed = updatedAt.map { (now - $0) / .seconds(1) } ?? 0
        level = max(input, level - Self.releaseRate * elapsed)
        updatedAt = now

        let holdExpired = holdUntil.map { now >= $0 } ?? true
        if input >= heldLevel || holdExpired {
            heldLevel = level
            holdUntil = now.advanced(by: Self.holdDuration)
        }
    }

    private static func decibels(for peak: Float?) -> Double {
        guard let peak, peak.isFinite, peak > 0 else { return minimum }
        return max(minimum, 20 * log10(Double(min(1, peak))))
    }
}
