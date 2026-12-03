import SwiftUI

extension View {
    /// Liquid Glass on macOS 26+, the regular material before it.
    ///
    /// Standard controls (toolbars, sidebars, segmented pickers) pick up glass on their own;
    /// this is only for Plainsong's own floating surfaces such as notice cards and the
    /// sidebar's bottom controls. The glass branch also needs the macOS 26 SDK (Swift 6.2),
    /// so older toolchains such as CI's Xcode 16 compile only the material fallback.
    @ViewBuilder
    func plainsongGlass(tint: Color? = nil, in shape: some Shape) -> some View {
        modifier(PlainsongGlassModifier(tint: tint, shape: shape))
    }
}

private struct PlainsongGlassModifier<S: Shape>: ViewModifier {
    let tint: Color?
    let shape: S

    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @ViewBuilder
    func body(content: Content) -> some View {
        if appTheme.usesASCIIChrome {
            let palette = ASCIIFrostPalette.resolve(
                colorScheme: colorScheme,
                reduceTransparency: reduceTransparency,
                increaseContrast: colorSchemeContrast == .increased
            )
            content
                .background {
                    ZStack {
                        if !reduceTransparency {
                            shape.fill(palette.effectiveMaterial)
                        }
                        shape.fill(palette.controlSurface)
                        if let tint {
                            shape.fill(tint)
                        }
                    }
                }
                .overlay {
                    shape.stroke(palette.borderGradient, lineWidth: 1)
                }
                .clipShape(shape)
        } else {
            nativeGlass(content)
        }
    }

    @ViewBuilder
    private func nativeGlass(_ content: Content) -> some View {
        #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                content.glassEffect(.regular.tint(tint), in: shape)
            } else {
                materialBackground(content)
            }
        #else
            materialBackground(content)
        #endif
    }

    private func materialBackground(_ content: Content) -> some View {
        content.background {
            ZStack {
                shape.fill(.regularMaterial)
                if let tint {
                    shape.fill(tint)
                }
            }
        }
    }
}
