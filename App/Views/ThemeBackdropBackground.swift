import AppKit
import EditorKit
import SwiftUI

/// The editor theme's backdrop behind the document column (project-reference.md §11): nothing for a
/// theme that paints its own background, the glass for a glass theme.
///
/// The editor and the live preview are transparent over it, so both panes, the jump bar,
/// the status bar and the inspector read as one pane of glass. It never takes clicks or
/// accessibility focus.
struct ThemeBackdropBackground: View {
    let backdrop: EditorThemeBackdrop

    var body: some View {
        switch backdrop {
        case .none:
            EmptyView()
        case let .glass(theme, style):
            GlassBackdrop(theme: theme, style: style)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }
}

/// One view across theme switches, so changing between glass themes recolors the glass
/// in place instead of rebuilding the blur.
private struct GlassBackdrop: NSViewRepresentable {
    let theme: GlassTheme
    let style: GlassBackdropView.Style

    func makeNSView(context _: Context) -> GlassBackdropView {
        GlassBackdropView(theme: theme, style: style)
    }

    func updateNSView(_ view: GlassBackdropView, context _: Context) {
        if view.theme != theme {
            view.theme = theme
        }
        if view.style != style {
            view.style = style
        }
    }
}
