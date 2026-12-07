import AppKit

extension NSFont {
    var tabularFigures: NSFont {
        NSFont(descriptor: fontDescriptor.addingAttributes([.featureSettings: [[
            NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
            NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector,
        ]]]), size: pointSize) ?? self
    }
}
