import MarkdownCore
import SwiftUI

/// Quiet bottom bar with document counts; the file type lives in the jump bar.
struct WorkspaceStatusBar: View {
    let statistics: TextStatistics?

    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var palette: ASCIIFrostPalette {
        ASCIIFrostPalette.resolve(
            colorScheme: colorScheme,
            reduceTransparency: reduceTransparency,
            increaseContrast: colorSchemeContrast == .increased
        )
    }

    var body: some View {
        if appTheme.usesASCIIChrome {
            asciiTelemetryBar
        } else {
            standardBar
        }
    }

    private var standardBar: some View {
        HStack(spacing: 6) {
            if let statistics {
                Text("\(statistics.lineCount) lines")
                Text("·").foregroundStyle(.tertiary)
                Text("\(statistics.wordCount) words")
                Text("·").foregroundStyle(.tertiary)
                Text("\(statistics.characterCount) characters")
            } else {
                Text("Counting…")
            }
            Spacer()
        }
        .font(.caption)
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .accessibilityElement(children: .combine)
    }

    private var asciiTelemetryBar: some View {
        HStack(spacing: 6) {
            Text("┌─")
                .foregroundStyle(palette.asciiCornerInk)
                .accessibilityHidden(true)

            if let statistics {
                telemetryMetric(label: "LN", value: statistics.lineCount)
                Text("│")
                    .foregroundStyle(palette.asciiCornerInk.opacity(0.65))
                    .accessibilityHidden(true)
                telemetryMetric(label: "WD", value: statistics.wordCount)
                Text("│")
                    .foregroundStyle(palette.asciiCornerInk.opacity(0.65))
                    .accessibilityHidden(true)
                telemetryMetric(label: "CH", value: statistics.characterCount)
            } else {
                Text("COUNTING…")
                    .foregroundStyle(palette.secondaryText)
            }

            Text("─┐")
                .foregroundStyle(palette.asciiCornerInk)
                .accessibilityHidden(true)

            Spacer()

            HStack(spacing: 5) {
                ASCIITelemetryDot(color: palette.accentPrimary)
                Text("\(appTheme.badgeGlyph) \(appTheme.shortBadge)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.accentPrimary)
                    .tracking(0.6)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(palette.controlSurface, in: Capsule())
            .overlay {
                Capsule().strokeBorder(palette.glassBorderEdge, lineWidth: 0.75)
            }
        }
        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
        .monospacedDigit()
        .padding(.horizontal, 12)
        .frame(height: 24)
        .asciiGlassSurface(.bar, showBorder: false)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: statistics)
        .accessibilityElement(children: .combine)
    }

    private func telemetryMetric(label: String, value: Int) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .foregroundStyle(palette.mutedText)
            Text(value, format: .number)
                .foregroundStyle(palette.primaryText)
                .contentTransition(.numericText())
        }
    }
}
