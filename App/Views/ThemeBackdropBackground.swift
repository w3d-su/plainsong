import AppKit
import EditorKit
import SwiftUI

/// The editor theme's backdrop behind the document column (14e1b24a:agent.md §11): nothing for a
/// theme that paints its own background, Prism Glass's animated light for that theme.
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
        case let .prismGlass(style):
            PrismGlassBackdrop(style: style)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
        }
    }
}

private struct PrismGlassBackdrop: NSViewRepresentable {
    let style: PrismGlassBackdropView.Style

    func makeNSView(context _: Context) -> PrismGlassBackdropView {
        PrismGlassBackdropView(style: style)
    }

    func updateNSView(_ view: PrismGlassBackdropView, context _: Context) {
        if view.style != style {
            view.style = style
        }
    }
}
