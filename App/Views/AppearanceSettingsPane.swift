import AppKit
import SwiftUI

struct AppearanceSettingsPane: View {
    @ObservedObject var preferences: PlainsongPreferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.asciiFrostMotionEnvironment) private var motionEnvironment

    private var showsFrostAnimationControls: Bool {
        preferences.showsASCIIFrostTheme || preferences.previewTheme == .asciiFrost
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    ForEach(PlainsongPreferences.AppTheme.allCases) { theme in
                        AppThemeCard(
                            theme: theme,
                            isSelected: preferences.appTheme == theme,
                            animatesFrost: preferences.animatesThemeBackground,
                            motionEnvironment: motionEnvironment
                        ) {
                            preferences.setAppTheme(theme)
                        }
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Theme")
            } footer: {
                SettingsFooter(
                    "A theme is a complete look. Choosing one also applies its editor palette and preview appearance; the Editor and Preview panes remain available for fine-tuning."
                )
            }

            Section {
                Toggle(isOn: Binding(
                    get: { preferences.animatesThemeBackground },
                    set: { preferences.setAnimatesThemeBackground($0) }
                )) {
                    Text("Animate theme background")
                    Text("Slow glyph drift, polar light, and a moving glass sheen.")
                }
                .disabled(!showsFrostAnimationControls)

                if showsFrostAnimationControls,
                   reduceMotion || reduceTransparency || motionEnvironment.increaseContrast
                {
                    Label(
                        reduceMotion
                            ? "Reduce Motion is on, so the frost stays still."
                            : motionEnvironment.increaseContrast
                            ? "Increase Contrast is on, so the frost uses an opaque surface."
                            : "Reduce Transparency is on, so the frost uses an opaque surface.",
                        systemImage: reduceMotion ? "figure.walk.motion" : "circle.lefthalf.filled"
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                }
            } footer: {
                SettingsFooter(
                    "Motion pauses automatically in Low Power Mode, when Plainsong is inactive, and when the window is hidden or occluded."
                )
            }
        }
        .formStyle(.grouped)
        .frame(height: 458)
    }
}

private struct AppThemeCard: View {
    let theme: PlainsongPreferences.AppTheme
    let isSelected: Bool
    let animatesFrost: Bool
    let motionEnvironment: ASCIIFrostMotionEnvironment
    let select: () -> Void

    private var motionPolicy: ASCIIFrostMotionPolicy {
        motionEnvironment.policy(userEnabled: animatesFrost)
    }

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 9) {
                artwork
                    .frame(height: 112)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(.white.opacity(0.18))
                    }

                HStack(spacing: 7) {
                    Text(theme.displayName)
                        .font(.headline)
                    Spacer(minLength: 4)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(
                            isSelected
                                ? AnyShapeStyle(ASCIIFrostPalette.cardAccent)
                                : AnyShapeStyle(.tertiary)
                        )
                        .contentTransition(.symbolEffect(.replace))
                }

                Text(theme.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2, reservesSpace: true)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor).opacity(isSelected ? 0.90 : 0.68))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isSelected ? ASCIIFrostPalette.cardAccent.opacity(0.9) : Color.primary.opacity(0.10),
                        lineWidth: isSelected ? 1.8 : 1
                    )
            }
            .shadow(
                color: isSelected ? ASCIIFrostPalette.cardAccent.opacity(0.18) : .clear,
                radius: 10,
                y: 3
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(theme.displayName). \(theme.summary)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .animation(motionPolicy.reduceMotion ? nil : .easeInOut(duration: 0.22), value: isSelected)
    }

    @ViewBuilder
    private var artwork: some View {
        switch theme {
        case .plainsong:
            PlainsongThemeCardArt()
        case .asciiFrost:
            FrostThemeCardArt(
                animationsEnabled: animatesFrost,
                motionEnvironment: motionEnvironment
            )
        }
    }
}

private struct PlainsongThemeCardArt: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                Image(systemName: "doc.text")
                capsule(width: 24)
                capsule(width: 34)
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(width: 54)
            .background(.regularMaterial)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 4) {
                    Circle().fill(.red.opacity(0.7))
                    Circle().fill(.yellow.opacity(0.7))
                    Circle().fill(.green.opacity(0.7))
                }
                .frame(width: 28, height: 6)

                Text("# Plainsong")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                capsule(width: 94, height: 5)
                capsule(width: 72, height: 5)
                capsule(width: 84, height: 5)
                Spacer(minLength: 0)
            }
            .padding(11)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(colorScheme == .dark ? Color(red: 0.12, green: 0.12, blue: 0.13) : Color.white)
        }
        .foregroundStyle(.secondary)
    }

    private func capsule(width: CGFloat, height: CGFloat = 4) -> some View {
        Capsule()
            .fill(.quaternary)
            .frame(width: width, height: height)
    }
}

private struct FrostThemeCardArt: View {
    let animationsEnabled: Bool
    let motionEnvironment: ASCIIFrostMotionEnvironment

    private var motionPolicy: ASCIIFrostMotionPolicy {
        motionEnvironment.policy(userEnabled: animationsEnabled)
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 12.0, paused: !motionPolicy.shouldAnimate)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate
            ZStack {
                LinearGradient(
                    colors: [
                        Color(red: 0.75, green: 0.96, blue: 1.00),
                        Color(red: 0.31, green: 0.72, blue: 0.85),
                        Color(red: 0.80, green: 0.95, blue: 1.00),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                FrostGlyphCanvas(phase: phase)
                    .opacity(motionPolicy.shouldAnimate ? 0.78 : 0.58)

                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        motionPolicy.usesOpaqueFallback
                            ? AnyShapeStyle(Color.white.opacity(0.96))
                            : AnyShapeStyle(.ultraThinMaterial)
                    )
                    .overlay {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(.white.opacity(0.62), lineWidth: 0.8)
                    }
                    .frame(width: 122, height: 78)
                    .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
                    .overlay {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("ASCII FROST")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color(red: 0.04, green: 0.24, blue: 0.30))
                            Capsule()
                                .fill(Color(red: 0.08, green: 0.42, blue: 0.51).opacity(0.34))
                                .frame(width: 78, height: 3)
                            Capsule()
                                .fill(Color(red: 0.08, green: 0.42, blue: 0.51).opacity(0.22))
                                .frame(width: 58, height: 3)
                            Text("// -12.4 C")
                                .font(.system(size: 7, design: .monospaced))
                                .foregroundStyle(Color(red: 0.06, green: 0.38, blue: 0.47).opacity(0.72))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 13)
                    }

                LinearGradient(
                    colors: [.clear, .white.opacity(0.36), .clear],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: 38, height: 160)
                .rotationEffect(.degrees(-16))
                .offset(x: motionPolicy.shouldAnimate ? CGFloat(sin(phase * 0.7)) * 118 : 36)
                .blendMode(.screen)
            }
        }
    }
}

private struct FrostGlyphCanvas: View {
    let phase: TimeInterval

    private let glyphs = ASCIIFrostPalette.glyphs

    var body: some View {
        Canvas { context, size in
            let cell: CGFloat = 17
            let columns = Int(ceil(size.width / cell)) + 1
            let rows = Int(ceil(size.height / cell)) + 2
            let offset = CGFloat(phase.truncatingRemainder(dividingBy: 8)) * 4

            for row in 0 ..< rows {
                for column in 0 ..< columns {
                    let index = abs((row &* 37) &+ (column &* 19)) % glyphs.count
                    guard (row &* 11 &+ column &* 7) % 5 != 0 else { continue }
                    let text = Text(String(glyphs[index]))
                        .font(.system(size: 8, weight: .medium, design: .monospaced))
                        .foregroundStyle(
                            Color(red: 0.02, green: 0.31, blue: 0.40)
                                .opacity((row + column).isMultiple(of: 3) ? 0.34 : 0.18)
                        )
                    context.draw(
                        text,
                        at: CGPoint(
                            x: CGFloat(column) * cell,
                            y: CGFloat(row) * cell + offset
                        )
                    )
                }
            }
        }
        .clipped()
    }
}
