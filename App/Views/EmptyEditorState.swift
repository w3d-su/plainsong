import SwiftUI

/// Detail column with no document: Open… plus the most recent items.
struct EmptyEditorState: View {
    @EnvironmentObject private var appState: AppState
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

    var body: some View {
        if appTheme.usesASCIIChrome {
            asciiHeroState
        } else {
            standardEmptyState
        }
    }

    private var standardEmptyState: some View {
        ContentUnavailableView {
            Label("No Document", systemImage: "doc.text")
        } description: {
            Text("Open a Markdown or MDX file, or a folder of posts.")
        } actions: {
            VStack(spacing: 14) {
                Button("Open…") {
                    appState.openFile()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                if !recentURLs.isEmpty {
                    VStack(spacing: 2) {
                        Text("Recent")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.bottom, 2)

                        ForEach(recentURLs, id: \.self) { url in
                            Button {
                                appState.openExternalFile(url)
                            } label: {
                                Label(url.lastPathComponent, systemImage: url.hasDirectoryPath ? "folder" : "doc.text")
                            }
                            .buttonStyle(.link)
                            .help(url.path(percentEncoded: false))
                        }
                    }
                }
            }
        }
    }

    private var asciiHeroState: some View {
        ZStack {
            VStack(spacing: 18) {
                asciiWordmarkBanner

                VStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Text(">")
                            .foregroundStyle(palette.accentPrimary)
                        Text("NO DOCUMENT LOADED")
                            .foregroundStyle(palette.primaryText)
                            .tracking(1.0)
                        ASCIIBlinkingCursor(color: palette.accentPrimary)
                    }
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))

                    Text("Open a Markdown or MDX file, or a folder of posts.")
                        .font(.system(size: 12, weight: .regular, design: .monospaced))
                        .foregroundStyle(palette.secondaryText)
                        .multilineTextAlignment(.center)
                }

                Button {
                    appState.openFile()
                } label: {
                    HStack(spacing: 8) {
                        Text("[")
                            .foregroundStyle(palette.asciiCornerInk)
                        Image(systemName: "folder.badge.plus")
                            .imageScale(.small)
                        Text("OPEN FILE OR FOLDER…")
                            .tracking(0.8)
                        Text("]")
                            .foregroundStyle(palette.asciiCornerInk)
                    }
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.accentPrimary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(palette.accentGlow, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.accentPrimary.opacity(0.6), lineWidth: 1)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open…")

                if !recentURLs.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ASCIISectionRuleHeader(title: "Recent", palette: palette)
                            .padding(.bottom, 2)

                        ForEach(recentURLs, id: \.self) { url in
                            ASCIIRecentFileRow(url: url, palette: palette) {
                                appState.openExternalFile(url)
                            }
                        }
                    }
                    .frame(maxWidth: 360)
                    .padding(.top, 4)
                }

                HStack(spacing: 10) {
                    ASCIITelemetryDot(color: palette.accentPrimary)
                    Text("\(appTheme.badgeGlyph) \(appTheme.shortBadge)  ·  ⌘O OPEN  ·  ⌘N NEW")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.mutedText)
                        .tracking(0.6)
                }
                .padding(.top, 4)
            }
            .padding(.horizontal, 34)
            .padding(.vertical, 28)
            .frame(maxWidth: 480)
            .asciiGlassSurface(.card, cornerRadius: 16, showCorners: true)
            .asciiGlassShimmer(cornerRadius: 16, intervalSeconds: 9.0)
            .shadow(
                color: palette.isDark
                    ? Color(hexRGB: 0x02060B, opacity: 0.55)
                    : Color(hexRGB: 0x0F172A, opacity: 0.08),
                radius: 26,
                y: 12
            )
            .padding(28)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var asciiWordmarkBanner: some View {
        VStack(spacing: 3) {
            Text("┌─────────────────────────────────────┐")
                .foregroundStyle(palette.asciiCornerInk)
            HStack(spacing: 0) {
                Text("│     ")
                    .foregroundStyle(palette.asciiCornerInk)
                Text("░▒▓  ")
                    .foregroundStyle(palette.accentSecondary.opacity(0.85))
                Text("P L A I N S O N G")
                    .fontWeight(.bold)
                    .foregroundStyle(palette.primaryText)
                Text("  ▓▒░")
                    .foregroundStyle(palette.accentSecondary.opacity(0.85))
                Text("     │")
                    .foregroundStyle(palette.asciiCornerInk)
            }
            HStack(spacing: 0) {
                Text("│")
                    .foregroundStyle(palette.asciiCornerInk)
                Text("   ─── frosted markdown studio ───   ")
                    .foregroundStyle(palette.secondaryText)
                Text("│")
                    .foregroundStyle(palette.asciiCornerInk)
            }
            Text("└─────────────────────────────────────┘")
                .foregroundStyle(palette.asciiCornerInk)
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Plainsong")
    }

    private var recentURLs: [URL] {
        Array(appState.recentItemURLs.prefix(5))
    }
}

private struct ASCIIRecentFileRow: View {
    let url: URL
    let palette: ASCIIFrostPalette
    let open: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Text(isHovered ? "▸" : ">")
                    .foregroundStyle(isHovered ? palette.accentPrimary : palette.asciiCornerInk)
                Image(systemName: url.hasDirectoryPath ? "folder" : "doc.text")
                    .imageScale(.small)
                    .foregroundStyle(isHovered ? palette.accentPrimary : palette.accentSecondary)
                Text(url.lastPathComponent)
                    .foregroundStyle(isHovered ? palette.primaryText : palette.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(url.hasDirectoryPath ? "[DIR]" : "[\(url.pathExtension.uppercased())]")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.mutedText)
            }
            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovered ? palette.hoverFill : .clear)
            )
            .overlay {
                if isHovered {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.accentPrimary.opacity(0.35), lineWidth: 0.75)
                }
            }
            .offset(x: isHovered ? 2 : 0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isHovered)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(url.path(percentEncoded: false))
    }
}
