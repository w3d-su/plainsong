import SwiftUI

struct ThemeSettingsPane: View {
    @ObservedObject var preferences: PlainsongPreferences
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        Form {
            Section {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(AppThemeRegistry.allThemes, id: \.id) { theme in
                        ThemeSwatchCard(
                            theme: theme,
                            isSelected: preferences.appThemeID == theme.id,
                            animationsEnabled: preferences.themeAnimationsEnabled && !reduceMotion
                        ) {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                                preferences.setAppTheme(theme.id)
                            }
                        }
                    }
                }
                .padding(.vertical, 2)
            } header: {
                Text("Workspace Theme")
            } footer: {
                footerText(themeFooterCopy)
            }

            Section {
                Toggle(isOn: Binding(
                    get: { preferences.themeAnimationsEnabled },
                    set: { preferences.setThemeAnimationsEnabled($0) }
                )) {
                    Text("Theme animations")
                    Text("Living ASCII backdrop, subtle glass shimmer, and telemetry accents.")
                }
                .disabled(!preferences.activeAppTheme.supportsAnimation)
                .accessibilityIdentifier("plainsong.settings.themeAnimations")
            } footer: {
                if reduceMotion {
                    footerText("macOS Reduce Motion is on. Animated themes show a calm static ASCII composition.")
                } else if !preferences.activeAppTheme.supportsAnimation {
                    footerText("Select an ASCII Frost theme to enable ambient glass and ASCII field animations.")
                }
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 420)
    }

    private func footerText(_ copy: String) -> some View {
        Text(copy)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var themeFooterCopy: String {
        if preferences.activeAppTheme.id.isASCIIFrostFamily {
            return """
            \(preferences.activeAppTheme.displayName) coordinates frosted window chrome, editor \
            syntax colors, and live preview automatically. HTML, PDF, and Print exports continue to \
            follow Preview › Appearance.
            """
        }
        return """
        Plainsong uses native macOS chrome alongside your Editor color theme and Preview \
        appearance settings.
        """
    }
}

private struct ThemeSwatchCard: View {
    let theme: AppThemeDefinition
    let isSelected: Bool
    let animationsEnabled: Bool
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isHovered = false
    @State private var shimmerPhase: CGFloat = -1.2

    var body: some View {
        let palette = theme.swatch.palette(for: colorScheme, appearanceMode: theme.appearanceMode)

        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                ThemeSwatchPreviewCanvas(
                    theme: theme,
                    palette: palette,
                    shimmerPhase: shimmerPhase,
                    showShimmer: theme.supportsAnimation && animationsEnabled && (isSelected || isHovered)
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(theme.badgeGlyph)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.accent.color)

                        Text(theme.displayName)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(palette.accent.color)
                        }
                    }

                    Text(theme.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 2)
            }
            .padding(7)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(isSelected ? 0.95 : 0.65))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isSelected
                            ? palette.accent.color
                            : Color(nsColor: .separatorColor).opacity(isHovered ? 0.75 : 0.4),
                        lineWidth: isSelected ? 2 : 1
                    )
            }
            .shadow(
                color: isSelected && theme.usesASCIIChrome ? palette.accent.color.opacity(0.22) : .clear,
                radius: 8,
                y: 2
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.16)) {
                isHovered = hovering
            }
            if hovering, theme.supportsAnimation, animationsEnabled {
                triggerShimmer()
            }
        }
        .onChange(of: isSelected) { _, selected in
            if selected, theme.supportsAnimation, animationsEnabled {
                triggerShimmer()
            }
        }
        .accessibilityLabel(theme.displayName)
        .accessibilityValue(theme.subtitle)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("plainsong.settings.theme.\(theme.id.rawValue)")
    }

    private func triggerShimmer() {
        shimmerPhase = -1.2
        withAnimation(.easeInOut(duration: 1.15)) {
            shimmerPhase = 1.4
        }
    }
}

private struct ThemeSwatchPreviewCanvas: View {
    let theme: AppThemeDefinition
    let palette: AppThemeSwatchPalette
    let shimmerPhase: CGFloat
    let showShimmer: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)

        ZStack {
            if theme.id == .asciiFrost {
                adaptiveBackdrop
            } else {
                palette.background.color
            }

            if theme.usesASCIIChrome {
                asciiAuroraOverlay
                asciiDotPattern
            }

            windowMiniature
                .padding(7)

            if theme.usesASCIIChrome {
                cornerOrnaments
            }

            if showShimmer {
                LinearGradient(
                    colors: [.clear, .white.opacity(0.22), .clear],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .frame(width: 72)
                .offset(x: shimmerPhase * 120)
                .allowsHitTesting(false)
            }
        }
        .frame(height: 68)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(palette.border.color, lineWidth: 1)
        }
    }

    private var adaptiveBackdrop: some View {
        HStack(spacing: 0) {
            theme.swatch.dark.background.color
            theme.swatch.light.background.color
        }
    }

    private var asciiAuroraOverlay: some View {
        ZStack {
            Circle()
                .fill(palette.accent.color.opacity(0.24))
                .frame(width: 76, height: 76)
                .blur(radius: 18)
                .offset(x: -54, y: -22)

            Circle()
                .fill(palette.secondaryAccent.color.opacity(0.20))
                .frame(width: 68, height: 68)
                .blur(radius: 16)
                .offset(x: 56, y: 24)
        }
        .allowsHitTesting(false)
    }

    private var asciiDotPattern: some View {
        VStack(spacing: 4) {
            Text("· : + ~ ░ · ┼ : ~ · + : ·")
            Text(": ~ · ┼ : + · ~ : ░ · + :")
            Text("· + : ~ · : ┼ ~ + · : ~ ·")
            Text("~ · : + ░ · ~ : + ┼ · : ~")
        }
        .font(.system(size: 8, weight: .regular, design: .monospaced))
        .foregroundStyle(palette.accent.color.opacity(0.22))
        .lineLimit(1)
        .allowsHitTesting(false)
    }

    private var windowMiniature: some View {
        VStack(spacing: 5) {
            HStack(spacing: 4) {
                Circle().fill(palette.text.color.opacity(0.28)).frame(width: 5, height: 5)
                Circle().fill(palette.text.color.opacity(0.22)).frame(width: 5, height: 5)
                Circle().fill(palette.text.color.opacity(0.18)).frame(width: 5, height: 5)
                Spacer()
                Text(theme.shortBadge)
                    .font(.system(size: 7.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.accent.color)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(palette.surface.color.opacity(0.85), in: Capsule())
                    .overlay(Capsule().strokeBorder(palette.border.color, lineWidth: 0.75))
            }

            HStack(spacing: 5) {
                VStack(alignment: .leading, spacing: 3) {
                    miniBar(palette.accent.color.opacity(0.7), width: 24, height: 3)
                    miniBar(palette.text.color.opacity(0.32), width: 30, height: 2.5)
                    miniBar(palette.text.color.opacity(0.22), width: 22, height: 2.5)
                    Spacer(minLength: 0)
                }
                .padding(5)
                .frame(minWidth: 44, maxWidth: 44, maxHeight: .infinity, alignment: .topLeading)
                .background(palette.surface.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(
                    palette.border.color,
                    lineWidth: 0.75
                ))

                VStack(alignment: .leading, spacing: 3.5) {
                    miniBar(palette.accent.color, width: 54, height: 3.5)
                    miniBar(palette.text.color.opacity(0.7), height: 2.5)
                    HStack(spacing: 4) {
                        miniBar(palette.secondaryAccent.color.opacity(0.85), width: 36, height: 2.5)
                        miniBar(palette.text.color.opacity(0.35), width: 42, height: 2.5)
                    }
                    miniBar(palette.accent.color.opacity(0.24), height: 6)
                    Spacer(minLength: 0)
                }
                .padding(5)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(palette.surface.color, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(
                    palette.border.color,
                    lineWidth: 0.75
                ))
            }
        }
    }

    @ViewBuilder
    private func miniBar(_ color: Color, width: CGFloat? = nil, height: CGFloat) -> some View {
        if let width {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: width, height: height)
        } else {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(maxWidth: .infinity, maxHeight: height)
        }
    }

    private var cornerOrnaments: some View {
        VStack {
            HStack {
                Text("┌")
                Spacer()
                Text("┐")
            }
            Spacer()
            HStack {
                Text("└")
                Spacer()
                Text("┘")
            }
        }
        .font(.system(size: 8.5, weight: .medium, design: .monospaced))
        .foregroundStyle(palette.accent.color.opacity(0.55))
        .padding(3)
        .allowsHitTesting(false)
    }
}

struct SettingsTabStrip: View {
    @Binding var selectedTab: SettingsView.Tab
    let activeTheme: AppThemeDefinition
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredTab: SettingsView.Tab?

    var body: some View {
        let palette = activeTheme.swatch.palette(for: colorScheme, appearanceMode: activeTheme.appearanceMode)

        HStack(spacing: 6) {
            ForEach(SettingsView.Tab.allCases) { tab in
                let isSelected = selectedTab == tab
                let isHovered = hoveredTab == tab
                let fillOpacity = isSelected ? (colorScheme == .dark ? 0.20 : 0.14) : (isHovered ? 0.06 : 0)
                let fillColor = isSelected ? palette.accent.color : Color.primary
                let borderOpacity = activeTheme.usesASCIIChrome ? 0.55 : 0.30

                Button { selectedTab = tab } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tab.systemImage)
                            .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? palette.accent.color : Color.secondary)
                            .frame(height: 17)
                        Text(tab.title)
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                            .lineLimit(1)
                    }
                    .frame(minWidth: 68)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        fillColor.opacity(fillOpacity),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.accent.color.opacity(borderOpacity), lineWidth: 1)
                        }
                    }
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    hoveredTab = hovering ? tab : (hoveredTab == tab ? nil : hoveredTab)
                }
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("plainsong.settings.tab.\(tab.rawValue)")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
    }
}
