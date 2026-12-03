import SwiftUI

struct PhosphorTide: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let palette = TidePalette(scheme)
        GeometryReader { geometry in
            ZStack {
                LinearGradient(
                    colors: [palette.sky, palette.water],
                    startPoint: .topTrailing, endPoint: .bottomLeading
                )
                if contrast != .increased {
                    RadialGradient(
                        colors: [palette.moon.opacity(0.20), .clear],
                        center: UnitPoint(x: 0.76, y: 0.28), startRadius: 0,
                        endRadius: max(100, geometry.size.width * 0.38)
                    )
                }
                Text(verbatim: Self.moon)
                    .font(.system(size: min(15, max(8, geometry.size.width / 62)),
                                  weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.moon)
                    .fixedSize()
                    .position(x: geometry.size.width * 0.76, y: geometry.size.height * 0.28)
                TideWaves()
                    .frame(height: geometry.size.height * 0.54)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static let moon = #"""
            .          +
         .-""""-.            .
       .'::'     '.
      /:::'        \
     |:::.          |
     |::::.         |      *
      \:::::.      /
       '.:::::.. .'
    .    '-....-'       .
    """#
}

struct TideWaves: View {
    @Environment(\.animatesTide) private var animates
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var activeState
    var compact = false

    var body: some View {
        Group {
            if animates, !reduceMotion, activeState == .key {
                TimelineView(.animation(minimumInterval: 1 / 8)) { timeline in
                    TideWaveFrame(
                        phase: timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 32)
                            * .pi / 16,
                        compact: compact
                    )
                }
            } else {
                TideWaveFrame(phase: 0, compact: compact)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct TideWaveFrame: View {
    @Environment(\.colorScheme) private var scheme
    let phase: Double
    let compact: Bool

    var body: some View {
        let palette = TidePalette(scheme)
        return Canvas { context, size in
            let fontSize: CGFloat = compact ? 8 : min(16, max(10, size.width / 70))
            let spacing = max(fontSize * 0.66, size.width / 110)
            let columns = Int(ceil(size.width / spacing))
            let layers = compact ? 3 : 10
            let glyphs = ["~", "/", "\\", ":", "."].map { glyph in
                context.resolve(Text(verbatim: glyph)
                    .font(.system(size: fontSize, weight: .medium, design: .monospaced)))
            }
            guard columns > 0 else { return }
            for layer in 0 ..< layers {
                let depth = Double(layer) / Double(layers - 1)
                var ink = context
                ink.opacity = 0.25 + 0.59 * depth
                var marks = glyphs
                for index in marks.indices {
                    marks[index].shading = .color(layer.isMultiple(of: 4) ? palette.moon : palette.foam)
                }
                for column in 0 ..< columns {
                    let angle = Double(column) / Double(columns) * 7.5 + depth * 2.2
                    let swell = sin(angle + phase) + 0.38 * sin(angle * 1.7 - phase)
                    let slope = cos(angle + phase) + 0.646 * cos(angle * 1.7 - phase)
                    let height = 0.19 + depth * 0.61 + swell * (0.05 + depth * 0.08)
                    let mark = Self.mark(slope: slope, depth: depth, speckle: (column + layer).isMultiple(of: 5))
                    ink.draw(marks[mark], at: CGPoint(x: Double(column) * spacing, y: size.height * height))
                }
            }
        }
    }

    private static func mark(slope: Double, depth: Double, speckle: Bool) -> Int {
        if speckle { return 4 }
        if depth < 0.3 { return 3 }
        if slope > 0.5 { return 2 }
        if slope < -0.5 { return 1 }
        return 0
    }
}
