import AppKit

extension FrostGlassBackdropNSView {
    func applyAppearanceColors() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        applyGlyphAndScanlineColors(isDark: isDark)
        applyAuroraColors(isDark: isDark)
        applyBeamColors(isDark: isDark)
        auroraLayer.locations = [0, 0.45, 0.75, 1]
        beamLayer.locations = [0, 0.45, 0.55, 1]
    }

    func applyGlyphAndScanlineColors(isDark: Bool) {
        let glyphColor = isDark
            ? NSColor(calibratedWhite: 0.82, alpha: 0.24)
            : NSColor(calibratedWhite: 0.20, alpha: 0.18)
        let scanlineColor = isDark
            ? NSColor(calibratedWhite: 0.90, alpha: 0.05)
            : NSColor(calibratedWhite: 0.25, alpha: 0.04)
        glyphCell.foregroundColor = glyphColor.cgColor
        scanlineLayer.backgroundColor = scanlineColor.cgColor
    }

    func applyAuroraColors(isDark: Bool) {
        let colors: [NSColor] = isDark
            ? [
                NSColor(calibratedRed: 0.24, green: 0.55, blue: 1, alpha: 0.18),
                NSColor(calibratedRed: 0.18, green: 0.72, blue: 0.80, alpha: 0.12),
                NSColor(calibratedRed: 0.48, green: 0.34, blue: 0.92, alpha: 0.08),
                .clear,
            ]
            : [
                NSColor(calibratedRed: 0.42, green: 0.71, blue: 1, alpha: 0.14),
                NSColor(calibratedRed: 0.35, green: 0.78, blue: 0.78, alpha: 0.09),
                NSColor(calibratedRed: 0.57, green: 0.42, blue: 0.86, alpha: 0.06),
                .clear,
            ]
        auroraLayer.colors = colors.map(\.cgColor)
    }

    func applyBeamColors(isDark: Bool) {
        let colors: [NSColor] = isDark
            ? [
                .clear,
                NSColor(calibratedWhite: 0.90, alpha: 0.08),
                NSColor(calibratedRed: 0.45, green: 0.70, blue: 1, alpha: 0.10),
                .clear,
            ]
            : [
                .clear,
                NSColor(calibratedWhite: 1, alpha: 0.16),
                NSColor(calibratedRed: 0.45, green: 0.70, blue: 1, alpha: 0.10),
                .clear,
            ]
        beamLayer.colors = colors.map(\.cgColor)
    }
}
