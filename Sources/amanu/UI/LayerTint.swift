import AppKit

@MainActor
protocol LayerTinted: NSView {
    func tintLayer()
}

extension LayerTinted {
    func retint() {
        effectiveAppearance.performAsCurrentDrawingAppearance { tintLayer() }
    }
}
