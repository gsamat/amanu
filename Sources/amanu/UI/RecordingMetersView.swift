import AppKit

/// Two independently metered tracks with a shared dBFS scale.
@MainActor
final class RecordingMetersView: NSView {
    private static let segmentCount = 24
    private static let rowSpacing: CGFloat = 38
    private let micName = localised("Microphone", "Микрофон")
    private let systemName = localised("Other side", "Собеседник")
    private let offLabel = localised("Off", "Выкл.")
    private var isActive = false
    private var mic = AudioMeterReading()
    private var system = AudioMeterReading()

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 94)
    }

    override init(frame: NSRect = .zero) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("recording-audio-meters")
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(localised("Recording levels", "Уровни записи"))
        toolTip = localised(
            "The other side is the system audio being recorded.",
            "Шкала собеседника показывает системный звук, который записывает Amanu.")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func update(mic micPeak: Float?, system systemPeak: Float?) {
        guard isActive else { return }
        let now = ContinuousClock.now
        let previous = (mic.level, mic.heldLevel, system.level, system.heldLevel)
        mic.update(peak: micPeak, at: now)
        system.update(peak: systemPeak, at: now)
        if previous != (mic.level, mic.heldLevel, system.level, system.heldLevel) {
            needsDisplay = true
        }
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if !active {
            mic = AudioMeterReading()
            system = AudioMeterReading()
        }
        needsDisplay = true
    }

    override func accessibilityValue() -> Any? {
        "\(micName) \(readout(mic.level)), \(systemName) \(readout(system.level))"
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawTrack(micName, reading: mic, barY: bounds.height - 30)
        drawTrack(systemName, reading: system, barY: bounds.height - 30 - Self.rowSpacing)

        let scaleFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        for (index, label) in ["−48", "−36", "−24", "−12", "0"].enumerated() {
            let fraction = CGFloat(index) / 4
            drawText(label, x: bounds.width * fraction, y: 7, anchor: fraction,
                     font: scaleFont, color: .secondaryLabelColor)
        }
    }

    private func drawTrack(_ name: String, reading: AudioMeterReading, barY: CGFloat) {
        drawText(name, x: 0, y: barY + 13, anchor: 0,
                 font: .systemFont(ofSize: 12, weight: .medium),
                 color: isActive ? .labelColor : .secondaryLabelColor)
        drawText(readout(reading.level), x: bounds.width, y: barY + 13, anchor: 1,
                 font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular),
                 color: .secondaryLabelColor)

        let gap: CGFloat = 2
        let count = Self.segmentCount
        let width = (bounds.width - CGFloat(count - 1) * gap) / CGFloat(count)
        guard width >= 2 else { return }
        let lit = segmentCount(at: reading.level)
        let marker = segmentCount(at: reading.heldLevel) - 1
        for index in 0..<count {
            let rect = NSRect(x: CGFloat(index) * (width + gap), y: barY, width: width, height: 9)
            let color: NSColor
            switch index {
            case count - 1: color = .systemRed
            case (count - 4)..<count: color = .systemOrange
            default: color = .systemGreen
            }
            (index < lit ? color : NSColor.labelColor.withAlphaComponent(0.12)).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2).fill()

            if index == marker {
                NSColor.labelColor.setFill()
                NSRect(x: rect.midX - 0.75, y: barY - 1, width: 1.5, height: 11).fill()
            }
        }
    }

    private func segmentCount(at level: Double) -> Int {
        let minimum = AudioMeterReading.minimum
        return Int((Double(Self.segmentCount) * (level - minimum) / -minimum).rounded(.up))
    }

    private func readout(_ level: Double) -> String {
        guard isActive else { return offLabel }
        let value = level <= AudioMeterReading.minimum ? "≤ −48" : String(Int(level.rounded()))
        return value + localised(" dBFS", " дБFS")
    }

    private func drawText(
        _ value: String, x: CGFloat, y: CGFloat, anchor: CGFloat, font: NSFont, color: NSColor
    ) {
        let text = NSAttributedString(string: value, attributes: [.font: font, .foregroundColor: color])
        text.draw(at: NSPoint(x: x - text.size().width * anchor, y: y))
    }
}
