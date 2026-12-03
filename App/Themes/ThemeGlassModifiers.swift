import SwiftUI

/// Visual hierarchy tiers for frosted-glass surfaces in the ASCII Frost theme family.
enum ASCIIGlassTier {
    case pane
    case bar
    case card
    case control
    case inset
}

extension View {
    /// Applies a frosted-glass acrylic surface with specular edge bevel and optional ASCII corner
    /// ornaments when an ASCII Frost theme is active; returns `self` unmodified in `.standard`.
    func asciiGlassSurface(
        _ tier: ASCIIGlassTier,
        cornerRadius: CGFloat = 0,
        showCorners: Bool = false,
        showBorder: Bool = true
    ) -> some View {
        modifier(
            ASCIIGlassSurfaceModifier(
                tier: tier,
                cornerRadius: cornerRadius,
                showCorners: showCorners,
                showBorder: showBorder
            )
        )
    }

    /// Subtle periodic diagonal glass specular sheen on hero cards (disabled under Reduce Motion).
    func asciiGlassShimmer(
        cornerRadius: CGFloat = 12,
        intervalSeconds: Double = 9.5
    ) -> some View {
        modifier(
            ASCIIGlassShimmerModifier(
                cornerRadius: cornerRadius,
                intervalSeconds: intervalSeconds
            )
        )
    }
}

/// Hairline divider that renders a native `Divider()` in `.standard` and an etched frosted-glass
/// hairline in ASCII Frost themes.
struct ThemedDivider: View {
    var axis: Axis = .horizontal

    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        if appTheme.usesASCIIChrome {
            let palette = ASCIIFrostPalette.resolve(
                colorScheme: colorScheme,
                reduceTransparency: reduceTransparency,
                increaseContrast: colorSchemeContrast == .increased
            )
            Rectangle()
                .fill(palette.divider)
                .frame(
                    width: axis == .vertical ? 1 : nil,
                    height: axis == .horizontal ? 1 : nil
                )
        } else {
            Divider()
        }
    }
}

private struct ASCIIGlassSurfaceModifier: ViewModifier {
    let tier: ASCIIGlassTier
    let cornerRadius: CGFloat
    let showCorners: Bool
    let showBorder: Bool

    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    func body(content: Content) -> some View {
        if appTheme.usesASCIIChrome {
            let palette = ASCIIFrostPalette.resolve(
                colorScheme: colorScheme,
                reduceTransparency: reduceTransparency,
                increaseContrast: colorSchemeContrast == .increased
            )
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            content
                .background {
                    ZStack {
                        if !reduceTransparency {
                            shape.fill(palette.effectiveMaterial)
                        }
                        shape.fill(surfaceColor(for: palette))
                        if tier == .card || tier == .bar {
                            shape.fill(
                                LinearGradient(
                                    colors: [
                                        palette.glassSpecularTop.opacity(palette.isDark ? 0.14 : 0.35),
                                        .clear,
                                    ],
                                    startPoint: .top,
                                    endPoint: .center
                                )
                            )
                        }
                    }
                }
                .overlay {
                    if showBorder {
                        if cornerRadius > 0 {
                            shape.strokeBorder(palette.borderGradient, lineWidth: 1)
                        } else {
                            Rectangle().strokeBorder(palette.glassBorderEdge.opacity(0.6), lineWidth: 0.5)
                        }
                    }
                }
                .overlay {
                    if showCorners {
                        ASCIICornerBracketsOverlay(
                            color: palette.asciiCornerInk,
                            inset: cornerRadius > 0 ? 5 : 4
                        )
                    }
                }
                .clipShape(shape)
        } else {
            content
        }
    }

    private func surfaceColor(for palette: ASCIIFrostPalette) -> Color {
        switch tier {
        case .pane:
            palette.paneSurface
        case .bar:
            palette.chromeBarSurface
        case .card:
            palette.cardSurface
        case .control:
            palette.controlSurface
        case .inset:
            palette.gutterSurface
        }
    }
}

private struct ASCIIGlassShimmerModifier: ViewModifier {
    let cornerRadius: CGFloat
    let intervalSeconds: Double

    @Environment(\.appTheme) private var appTheme
    @Environment(\.appThemeAnimationsEnabled) private var animationsEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.asciiBackdropOverrideTime) private var overrideTime

    @State private var anchorDate = Date()

    private var isAnimating: Bool {
        appTheme.usesASCIIChrome
            && appTheme.supportsAnimation
            && animationsEnabled
            && !reduceMotion
            && overrideTime == nil
            && controlActiveState != .inactive
            && scenePhase == .active
    }

    func body(content: Content) -> some View {
        if appTheme.usesASCIIChrome {
            content.overlay {
                if isAnimating {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { timeline in
                        let elapsed = timeline.date.timeIntervalSince(anchorDate)
                        let cycle = elapsed.truncatingRemainder(dividingBy: max(3.0, intervalSeconds))
                        let sweepDuration = 1.35
                        if cycle < sweepDuration {
                            let progress = cycle / sweepDuration
                            shimmerBand(progress: progress)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
        } else {
            content
        }
    }

    private func shimmerBand(progress: Double) -> some View {
        let shimmerColor = colorScheme == .dark
            ? Color(hexRGB: 0xBAE6FD, opacity: 0.14)
            : Color.white.opacity(0.45)
        return GeometryReader { proxy in
            let span = proxy.size.width + proxy.size.height
            let offset = CGFloat(progress * 2.0 - 0.5) * span
            LinearGradient(
                colors: [.clear, shimmerColor, .clear],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .frame(width: max(80, proxy.size.width * 0.35), height: proxy.size.height * 2.0)
            .rotationEffect(.degrees(18))
            .offset(x: offset - proxy.size.width * 0.4, y: -proxy.size.height * 0.4)
        }
    }
}
