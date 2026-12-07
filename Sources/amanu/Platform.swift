enum Platform {
    #if arch(arm64)
    static let supportsAppleSiliconModels = true
    #else
    static let supportsAppleSiliconModels = false
    #endif

    static var supportsLocalModels: Bool { supportsAppleSiliconModels }
    static let supportsAnyLocalEngine = true

    static func supportsLocalEngine(_ engine: String, appleSilicon: Bool = supportsAppleSiliconModels) -> Bool {
        switch engine {
        case "whisper", "gigaam": true
        case "parakeet": appleSilicon
        default: false
        }
    }

    static func defaultLocalEngine(appleSilicon: Bool = supportsAppleSiliconModels) -> String {
        appleSilicon ? "parakeet" : "whisper"
    }

    static func resolvedLocalEngine(_ configured: String, appleSilicon: Bool = supportsAppleSiliconModels) -> String {
        supportsLocalEngine(configured, appleSilicon: appleSilicon) ? configured : defaultLocalEngine(appleSilicon: appleSilicon)
    }
}
