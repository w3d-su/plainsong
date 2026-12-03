import SwiftUI

/// Inline notice shown as a floating glass card above the editor.
///
/// Message leads and actions trail (primary action last), so every editor notice reads the
/// same way. The card sits in the layout rather than over the text, so it never hides
/// content.
struct NoticeBar<Actions: View>: View {
    enum Tone {
        case neutral
        case caution
        case critical

        var tint: Color {
            switch self {
            case .neutral:
                .secondary
            case .caution:
                .orange
            case .critical:
                .red
            }
        }

        var glassTint: Color? {
            switch self {
            case .neutral:
                nil
            case .caution, .critical:
                tint.opacity(0.18)
            }
        }
    }

    let tone: Tone
    let systemImage: String
    let message: String
    @ViewBuilder let actions: () -> Actions

    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var palette: ASCIIFrostPalette {
        ASCIIFrostPalette.resolve(
            colorScheme: colorScheme,
            reduceTransparency: reduceTransparency,
            increaseContrast: colorSchemeContrast == .increased
        )
    }

    private func asciiRailColor(for palette: ASCIIFrostPalette) -> Color {
        switch tone {
        case .neutral:
            palette.accentPrimary
        case .caution:
            palette.telemetryAmber
        case .critical:
            palette.telemetryCritical
        }
    }

    var body: some View {
        let useASCII = appTheme.usesASCIIChrome
        HStack(alignment: .center, spacing: 10) {
            if useASCII {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(asciiRailColor(for: palette))
                    .frame(width: 3, height: 22)
                    .accessibilityHidden(true)
            }

            Image(systemName: systemImage)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(useASCII ? asciiRailColor(for: palette) : tone.tint)
                .imageScale(.large)
                .accessibilityHidden(true)

            Text(message)
                .font(useASCII ? .system(size: 12, weight: .regular, design: .monospaced) : .callout)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 8) {
                actions()
            }
            .controlSize(.small)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background {
            if !useASCII {
                EmptyView()
            }
        }
        .modifier(NoticeBarSurfaceModifier(tone: tone, useASCII: useASCII))
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .accessibilityElement(children: .contain)
    }
}

private struct NoticeBarSurfaceModifier<Actions: View>: ViewModifier {
    let tone: NoticeBar<Actions>.Tone
    let useASCII: Bool

    func body(content: Content) -> some View {
        if useASCII {
            content
                .asciiGlassSurface(.card, cornerRadius: 12, showCorners: true)
                .asciiGlassShimmer(cornerRadius: 12, intervalSeconds: 11.0)
        } else {
            content.plainsongGlass(
                tint: tone.glassTint,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
        }
    }
}
