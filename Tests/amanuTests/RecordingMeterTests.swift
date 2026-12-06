import Testing

@testable import amanu

struct RecordingMeterTests {
    @Test("Meter reads keep a brief loud packet and consume it only once")
    func preservesBriefPeak() {
        let start = ContinuousClock.now
        var peaks = AudioMeterPeak()
        peaks.add(0.8, at: start)
        peaks.add(0.05, at: start.advanced(by: .milliseconds(5)))

        #expect(peaks.take(at: start.advanced(by: .milliseconds(20))) == 0.8)
        #expect(peaks.take(at: start.advanced(by: .milliseconds(30))) == nil)
    }

    @Test("A peak from before the window opened cannot appear as current audio")
    func expiresOldPeak() {
        let start = ContinuousClock.now
        var peaks = AudioMeterPeak()
        peaks.add(0.8, at: start)
        let reopened = start.advanced(by: .seconds(10))
        #expect(peaks.take(at: reopened) == nil)

        peaks.add(0.8, at: start)
        peaks.add(0.1, at: reopened)
        #expect(peaks.take(at: reopened) == 0.1)
    }

    @Test("The peak marker remains after the live segments fall back")
    func holdsAndReleasesPeak() {
        let start = ContinuousClock.now
        var meter = AudioMeterReading()
        meter.update(peak: 0.5, at: start)
        #expect(abs(meter.level - (-6.02)) < 0.01)

        meter.update(peak: nil, at: start.advanced(by: .milliseconds(300)))
        #expect(meter.level == -48)
        #expect(abs(meter.heldLevel - (-6.02)) < 0.01)

        meter.update(peak: nil, at: start.advanced(by: .seconds(1)))
        #expect(meter.heldLevel == -48)
    }

    @Test("Silent, non-finite, and over-range samples keep the display within its scale")
    func clampsToFiniteScale() {
        let start = ContinuousClock.now
        for invalid: Float in [0, .nan, .infinity, -1] {
            var meter = AudioMeterReading()
            meter.update(peak: invalid, at: start)
            #expect(meter.level == -48)
            #expect(meter.heldLevel == -48)
        }
        var meter = AudioMeterReading()
        meter.update(peak: 2, at: start)
        #expect(meter.level == 0)
    }
}
