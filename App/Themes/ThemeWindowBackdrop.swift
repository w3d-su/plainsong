import AppKit
import SwiftUI

/// Window-wide frosted glass + living ASCII backdrop mounted behind `WorkspaceWindowContent`
/// when the active `AppThemeDefinition` opts into `usesFrostedWindowChrome`.
///
/// Never mounted when `appTheme.isStandard` is true so Plainsong's default native window
/// chrome pays zero rendering or compositing cost.
struct ThemeWindowBackdrop: View {
    /// Pass `false` on secondary columns (such as the macOS 27 `NavigationSplitView` sidebar)
    /// so each window drives at most one 15-FPS `TimelineView` animation loop.
    var isAnimated = true

    @Environment(\.appTheme) private var appTheme
    @Environment(\.appThemeAnimationsEnabled) private var animationsEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var scanRevealProgress: CGFloat = 1.2
    @State private var isShowingScanReveal = false

    private var palette: ASCIIFrostPalette {
        let resolvedScheme = appTheme.preferredColorScheme ?? colorScheme
        return ASCIIFrostPalette.resolve(
            colorScheme: resolvedScheme,
            reduceTransparency: reduceTransparency,
            increaseContrast: colorSchemeContrast == .increased
        )
    }

    var body: some View {
        if appTheme.usesFrostedWindowChrome {
            ZStack {
                if !reduceTransparency {
                    ThemeVisualEffectBackdrop(
                        material: palette.isDark ? .hudWindow : .underWindowBackground
                    )
                }

                LinearGradient(
                    colors: [palette.backdropBase, palette.backdropBottomTint],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                ASCIIBackdropView(
                    palette: palette,
                    animationsEnabled: isAnimated && animationsEnabled && appTheme.supportsAnimation
                )

                if isAnimated, isShowingScanReveal {
                    ThemeScanlineRevealOverlay(
                        accent: palette.accentPrimary,
                        progress: scanRevealProgress
                    )
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: appTheme.id) { oldID, newID in
                guard isAnimated,
                      oldID != newID,
                      newID.isASCIIFrostFamily,
                      animationsEnabled,
                      !reduceMotion
                else {
                    return
                }
                triggerScanlineReveal()
            }
        }
    }

    private func triggerScanlineReveal() {
        scanRevealProgress = -0.15
        isShowingScanReveal = true
        withAnimation(.easeOut(duration: 0.36)) {
            scanRevealProgress = 1.18
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(380))
            isShowingScanReveal = false
        }
    }
}

/// Behind-window AppKit vibrancy layer providing authentic macOS desktop frost tinting.
private struct ThemeVisualEffectBackdrop: NSViewRepresentable {
    let material: NSVisualEffectView.Material

    func makeNSView(context _: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context _: Context) {
        if nsView.material != material {
            nsView.material = material
        }
    }
}

/// One-shot horizontal glass scanline sweep played when transitioning into an ASCII Frost theme.
private struct ThemeScanlineRevealOverlay: View {
    let accent: Color
    let progress: CGFloat

    var body: some View {
        GeometryReader { proxy in
            let beamY = proxy.size.height * progress
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [.clear, accent.opacity(0.18)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 56)

                Rectangle()
                    .fill(accent.opacity(0.62))
                    .frame(height: 1.5)
                    .shadow(color: accent.opacity(0.55), radius: 6, y: 0)
            }
            .frame(width: proxy.size.width)
            .offset(y: beamY - 56)
        }
        .clipped()
        .allowsHitTesting(false)
    }
}
