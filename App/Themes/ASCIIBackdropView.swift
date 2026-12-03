import SwiftUI

private struct ASCIIBackdropOverrideTimeKey: EnvironmentKey {
    static let defaultValue: TimeInterval? = nil
}

extension EnvironmentValues {
    /// Deterministic timestamp override used by visual snapshot tests to capture exact frames.
    var asciiBackdropOverrideTime: TimeInterval? {
        get { self[ASCIIBackdropOverrideTimeKey.self] }
        set { self[ASCIIBackdropOverrideTimeKey.self] = newValue }
    }
}

/// Isolated leaf view rendering the living 2D ASCII interference field and ambient aurora lobes.
///
/// Observes no `AppState` and runs at a battery-friendly 15 FPS with pre-resolved `ResolvedText`
/// glyphs so each frame completes in sub-millisecond time without touching the editor typing path.
struct ASCIIBackdropView: View {
    let palette: ASCIIFrostPalette
    let animationsEnabled: Bool
    var overrideTime: TimeInterval?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.asciiBackdropOverrideTime) private var envOverrideTime

    @State private var anchorDate = Date()

    private static let cellWidth: CGFloat = 18
    private static let cellHeight: CGFloat = 22
    private static let frameInterval: TimeInterval = 1.0 / 15.0

    private var effectiveOverrideTime: TimeInterval? {
        overrideTime ?? envOverrideTime
    }

    private var shouldAnimate: Bool {
        effectiveOverrideTime == nil
            && animationsEnabled
            && !reduceMotion
            && controlActiveState != .inactive
            && scenePhase == .active
    }

    var body: some View {
        Group {
            if let fixedTime = effectiveOverrideTime {
                ASCIIFieldCanvas(palette: palette, time: fixedTime)
            } else if shouldAnimate {
                TimelineView(.animation(minimumInterval: Self.frameInterval, paused: false)) { timeline in
                    let elapsed = max(0, timeline.date.timeIntervalSince(anchorDate))
                    ASCIIFieldCanvas(palette: palette, time: ASCIIFieldSimulation.staticFrameTime + elapsed)
                }
            } else {
                ASCIIFieldCanvas(palette: palette, time: ASCIIFieldSimulation.staticFrameTime)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Pure drawing canvas that caches pre-resolved monospaced glyphs per palette configuration.
private struct ASCIIFieldCanvas: View {
    let palette: ASCIIFrostPalette
    let time: Double

    private static let cellWidth: CGFloat = 18
    private static let cellHeight: CGFloat = 22
    private static let glyphFont = Font.system(size: 11, weight: .regular, design: .monospaced)
    private static let crestFont = Font.system(size: 11, weight: .semibold, design: .monospaced)

    var body: some View {
        Canvas(opaque: false, rendersAsynchronously: false) { context, size in
            guard size.width > 0, size.height > 0 else { return }

            let columns = max(1, Int(ceil(size.width / Self.cellWidth)) + 1)
            let rows = max(1, Int(ceil(size.height / Self.cellHeight)) + 1)
            let frame = ASCIIFieldSimulation.sample(time: time, columns: columns, rows: rows)

            drawAuroraLobes(frame.auroraLobes, in: &context, size: size)
            drawCoordinateGridTicks(columns: columns, rows: rows, in: &context)
            drawGlyphField(frame, in: &context)
            drawEdgeVignette(in: &context, size: size)
        }
    }

    private func drawAuroraLobes(
        _ lobes: [ASCIIAuroraLobe],
        in context: inout GraphicsContext,
        size: CGSize
    ) {
        let baseDimension = max(size.width, size.height)
        let colors = [
            palette.ambientAuroraPrimary,
            palette.ambientAuroraSecondary,
            palette.ambientAuroraTertiary,
        ]

        for (idx, lobe) in lobes.enumerated() {
            let center = CGPoint(
                x: size.width * lobe.centerX,
                y: size.height * lobe.centerY
            )
            let radius = baseDimension * lobe.radiusFactor
            let color = colors[idx % colors.count]
            let gradient = Gradient(stops: [
                .init(color: color.opacity(lobe.intensity), location: 0.0),
                .init(color: color.opacity(lobe.intensity * 0.42), location: 0.48),
                .init(color: color.opacity(0.0), location: 1.0),
            ])
            let rect = CGRect(
                x: center.x - radius,
                y: center.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            context.fill(
                Path(ellipseIn: rect),
                with: .radialGradient(
                    gradient,
                    center: center,
                    startRadius: 0,
                    endRadius: radius
                )
            )
        }
    }

    private func drawCoordinateGridTicks(
        columns: Int,
        rows: Int,
        in context: inout GraphicsContext
    ) {
        var tickPath = Path()
        let tickRadius: CGFloat = 2.0
        for row in stride(from: 2, to: rows, by: 6) {
            let posY = CGFloat(row) * Self.cellHeight + Self.cellHeight * 0.5
            for col in stride(from: 2, to: columns, by: 8) {
                let posX = CGFloat(col) * Self.cellWidth + Self.cellWidth * 0.5
                tickPath.move(to: CGPoint(x: posX - tickRadius, y: posY))
                tickPath.addLine(to: CGPoint(x: posX + tickRadius, y: posY))
                tickPath.move(to: CGPoint(x: posX, y: posY - tickRadius))
                tickPath.addLine(to: CGPoint(x: posX, y: posY + tickRadius))
            }
        }
        context.stroke(tickPath, with: .color(palette.asciiGridTick), lineWidth: 0.75)
    }

    private func drawGlyphField(
        _ frame: ASCIIFieldFrame,
        in context: inout GraphicsContext
    ) {
        let mutedGlyphs = ASCIIFieldSimulation.glyphRamp.map { symbol in
            context.resolve(
                Text(symbol)
                    .font(Self.glyphFont)
                    .foregroundColor(palette.asciiGlyphMuted)
            )
        }
        let crestGlyphs = ASCIIFieldSimulation.glyphRamp.map { symbol in
            context.resolve(
                Text(symbol)
                    .font(Self.crestFont)
                    .foregroundColor(palette.asciiGlyphCrest)
            )
        }

        let mutedSpan = palette.glyphMutedMaxAlpha - palette.glyphMutedMinAlpha
        let crestSpan = palette.glyphCrestMaxAlpha - palette.glyphCrestMinAlpha

        for cell in frame.cells {
            guard cell.glyphIndex >= 0, cell.glyphIndex < mutedGlyphs.count else { continue }
            let center = CGPoint(
                x: CGFloat(cell.column) * Self.cellWidth + Self.cellWidth * 0.5,
                y: CGFloat(cell.row) * Self.cellHeight + Self.cellHeight * 0.5
            )

            let resolved = cell.isCrest ? crestGlyphs[cell.glyphIndex] : mutedGlyphs[cell.glyphIndex]
            let alpha = cell.isCrest
                ? palette.glyphCrestMinAlpha + cell.intensity * crestSpan
                : palette.glyphMutedMinAlpha + cell.intensity * mutedSpan

            context.opacity = alpha
            context.draw(resolved, at: center, anchor: .center)
        }
        context.opacity = 1.0
    }

    private func drawEdgeVignette(
        in context: inout GraphicsContext,
        size: CGSize
    ) {
        let edgeColor = palette.isDark
            ? Color(hexRGB: 0x03060A, opacity: 0.34)
            : Color(hexRGB: 0xC8DCE8, opacity: 0.24)
        let topStrip = CGRect(x: 0, y: 0, width: size.width, height: min(56, size.height * 0.16))
        context.fill(
            Path(topStrip),
            with: .linearGradient(
                Gradient(colors: [edgeColor, .clear]),
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: 0, y: topStrip.maxY)
            )
        )
        let bottomHeight = min(48, size.height * 0.14)
        let bottomStrip = CGRect(x: 0, y: size.height - bottomHeight, width: size.width, height: bottomHeight)
        context.fill(
            Path(bottomStrip),
            with: .linearGradient(
                Gradient(colors: [.clear, edgeColor]),
                startPoint: CGPoint(x: 0, y: bottomStrip.minY),
                endPoint: CGPoint(x: 0, y: bottomStrip.maxY)
            )
        )
    }
}
