import SwiftUI

/// Crisp monospaced box-drawing corner brackets (`┌`, `┐`, `└`, `┘`) drawn as a lightweight,
/// hit-test-transparent `Canvas` overlay around frosted glass cards and bars.
struct ASCIICornerBracketsOverlay: View {
    let color: Color
    var inset: CGFloat = 5
    var fontSize: CGFloat = 9

    var body: some View {
        Canvas(opaque: false, rendersAsynchronously: false) { context, size in
            guard size.width >= 24, size.height >= 20 else { return }
            let font = Font.system(size: fontSize, weight: .medium, design: .monospaced)
            let topLeft = context.resolve(Text("┌").font(font).foregroundColor(color))
            let topRight = context.resolve(Text("┐").font(font).foregroundColor(color))
            let bottomLeft = context.resolve(Text("└").font(font).foregroundColor(color))
            let bottomRight = context.resolve(Text("┘").font(font).foregroundColor(color))

            context.draw(topLeft, at: CGPoint(x: inset, y: inset), anchor: .topLeading)
            context.draw(topRight, at: CGPoint(x: size.width - inset, y: inset), anchor: .topTrailing)
            context.draw(bottomLeft, at: CGPoint(x: inset, y: size.height - inset), anchor: .bottomLeading)
            context.draw(
                bottomRight,
                at: CGPoint(x: size.width - inset, y: size.height - inset),
                anchor: .bottomTrailing
            )
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Monospaced ASCII section header rule (`┌─ TITLE ──────────────`) used in the Inspector.
struct ASCIISectionRuleHeader: View {
    let title: String
    let palette: ASCIIFrostPalette

    var body: some View {
        HStack(spacing: 5) {
            Text("┌─")
                .foregroundStyle(palette.asciiCornerInk)
            Text(title.uppercased())
                .foregroundStyle(palette.accentPrimary)
                .fontWeight(.semibold)
                .tracking(0.8)
            GeometryReader { proxy in
                let dashCount = max(2, Int(proxy.size.width / 6.5))
                Text(String(repeating: "─", count: dashCount))
                    .foregroundStyle(palette.asciiCornerInk.opacity(0.65))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 13)
        }
        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(.isHeader)
    }
}

/// Animated 10-frame Braille telemetry spinner (`⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏`) for saving states in ASCII Frost.
struct ASCIIBrailleSpinner: View {
    let color: Color

    @Environment(\.appThemeAnimationsEnabled) private var animationsEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.asciiBackdropOverrideTime) private var overrideTime

    private static let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

    private var shouldAnimate: Bool {
        animationsEnabled && !reduceMotion && controlActiveState != .inactive && overrideTime == nil
    }

    var body: some View {
        Group {
            if shouldAnimate {
                TimelineView(.animation(minimumInterval: 0.1, paused: false)) { timeline in
                    let index = Int(timeline.date.timeIntervalSinceReferenceDate * 10) % Self.frames.count
                    Text(Self.frames[abs(index)])
                }
            } else {
                Text("◈")
            }
        }
        .font(.system(size: 11, weight: .semibold, design: .monospaced))
        .foregroundStyle(color)
        .accessibilityLabel("Saving")
    }
}

/// Calm breathing telemetry indicator dot (`●`) for the status bar badge.
struct ASCIITelemetryDot: View {
    let color: Color

    @Environment(\.appThemeAnimationsEnabled) private var animationsEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.asciiBackdropOverrideTime) private var overrideTime

    private var shouldAnimate: Bool {
        animationsEnabled
            && !reduceMotion
            && controlActiveState != .inactive
            && scenePhase == .active
            && overrideTime == nil
    }

    var body: some View {
        Group {
            if shouldAnimate {
                TimelineView(.animation(minimumInterval: 1.0 / 12.0, paused: false)) { timeline in
                    let phase = timeline.date.timeIntervalSinceReferenceDate * (2.0 * .pi / 2.6)
                    let opacity = 0.48 + 0.52 * (0.5 + 0.5 * sin(phase))
                    dot(opacity: opacity)
                }
            } else {
                dot(opacity: 0.88)
            }
        }
        .accessibilityHidden(true)
    }

    private func dot(opacity: Double) -> some View {
        Circle()
            .fill(color)
            .frame(width: 5.5, height: 5.5)
            .opacity(opacity)
            .shadow(color: color.opacity(opacity * 0.65), radius: 3)
    }
}

/// Crisp monospaced terminal block caret (`█`) with soft periodic blink for the Empty Editor hero card.
struct ASCIIBlinkingCursor: View {
    let color: Color

    @Environment(\.appThemeAnimationsEnabled) private var animationsEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.asciiBackdropOverrideTime) private var overrideTime

    private var shouldAnimate: Bool {
        animationsEnabled
            && !reduceMotion
            && controlActiveState != .inactive
            && scenePhase == .active
            && overrideTime == nil
    }

    var body: some View {
        Group {
            if shouldAnimate {
                TimelineView(.animation(minimumInterval: 1.0 / 12.0, paused: false)) { timeline in
                    let fraction = timeline.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: 1.05) / 1.05
                    let visible = fraction < 0.55
                    let opacity = if visible {
                        1.0
                    } else if fraction < 0.65 {
                        1.0 - (fraction - 0.55) / 0.10 * 0.82
                    } else {
                        0.18
                    }
                    cursorGlyph(opacity: opacity)
                }
            } else {
                cursorGlyph(opacity: 0.92)
            }
        }
        .accessibilityHidden(true)
    }

    private func cursorGlyph(opacity: Double) -> some View {
        Text("█")
            .font(.system(size: 12, weight: .regular, design: .monospaced))
            .foregroundStyle(color.opacity(opacity))
            .shadow(color: color.opacity(opacity * 0.45), radius: 4)
    }
}
