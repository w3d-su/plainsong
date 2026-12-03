import AppKit
import SwiftUI

/// The system sidebar material for the pre-macOS 27 shell, so its fixed-width sidebar picks
/// up the same translucency, desktop tinting, and inactive-window dimming as Finder and Mail.
///
/// macOS 27+ uses `NavigationSplitView`, whose sidebar the system draws as Liquid Glass.
struct SidebarMaterialBackground: NSViewRepresentable {
    func makeNSView(context _: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_: NSVisualEffectView, context _: Context) {}
}

/// Switches between the native sidebar vibrancy in `.standard` and the frosted ASCII glass pane
/// glaze in ASCII Frost themes so the window's living ASCII field refracts cleanly behind it.
struct ThemedSidebarBackground: View {
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        if appTheme.usesFrostedWindowChrome {
            let palette = ASCIIFrostPalette.resolve(
                colorScheme: colorScheme,
                reduceTransparency: reduceTransparency,
                increaseContrast: colorSchemeContrast == .increased
            )
            ZStack {
                if !reduceTransparency {
                    Rectangle().fill(palette.effectiveMaterial)
                }
                Rectangle().fill(palette.paneSurface)
            }
        } else {
            SidebarMaterialBackground()
        }
    }
}

/// Frosted glass selection pill drawn behind the selected sidebar row when ASCII Frost is active.
struct SidebarASCIISelectedRowPill: View {
    let palette: ASCIIFrostPalette

    var body: some View {
        let fill = palette.isDark
            ? Color(hexRGB: 0x0F2B36, opacity: 0.78)
            : Color(hexRGB: 0xC6EFE8, opacity: 0.80)
        let border = palette.accentPrimary.opacity(palette.isDark ? 0.58 : 0.52)
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(fill)
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.85)
            }
            .overlay(alignment: .leading) {
                Capsule()
                    .fill(palette.accentPrimary)
                    .frame(width: 2.5)
                    .padding(.vertical, 4)
                    .padding(.leading, 2.5)
            }
    }
}

struct SidebarASCIIListRowModifier: ViewModifier {
    let isSelected: Bool
    let themeStyle: WorkspaceSidebarThemeStyle

    @ViewBuilder
    func body(content: Content) -> some View {
        if themeStyle.usesASCIIChrome {
            content.listRowBackground(Color.clear)
        } else {
            content
        }
    }
}

/// Suppresses AppKit's opaque native `NSOutlineView` selection backdrop while ASCII Frost is
/// active so `SidebarASCIISelectedRowPill` renders cleanly in both Light and Dark appearances
/// without affecting keyboard navigation or accessibility selection.
struct SidebarSelectionStyleAccessor: NSViewRepresentable {
    let suppressSystemSelectionHighlight: Bool

    func makeNSView(context _: Context) -> ProbeView {
        let view = ProbeView()
        view.suppressSystemSelectionHighlight = suppressSystemSelectionHighlight
        return view
    }

    func updateNSView(_ nsView: ProbeView, context _: Context) {
        nsView.suppressSystemSelectionHighlight = suppressSystemSelectionHighlight
        nsView.scheduleApply()
    }

    final class ProbeView: NSView {
        var suppressSystemSelectionHighlight = false
        private weak var trackedTableView: NSTableView?
        private var originalHighlightStyle: NSTableView.SelectionHighlightStyle?

        override func hitTest(_: NSPoint) -> NSView? {
            nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleApply()
        }

        override func layout() {
            super.layout()
            applyHighlightStyle()
        }

        func scheduleApply() {
            applyHighlightStyle()
            DispatchQueue.main.async { [weak self] in
                self?.applyHighlightStyle()
            }
        }

        private func applyHighlightStyle() {
            guard let tableView = trackedTableView ?? findSiblingTableView() else { return }
            trackedTableView = tableView
            if suppressSystemSelectionHighlight {
                if originalHighlightStyle == nil {
                    originalHighlightStyle = tableView.selectionHighlightStyle
                }
                if tableView.selectionHighlightStyle != .none {
                    tableView.selectionHighlightStyle = .none
                    tableView.needsDisplay = true
                }
            } else if let originalHighlightStyle {
                if tableView.selectionHighlightStyle != originalHighlightStyle {
                    tableView.selectionHighlightStyle = originalHighlightStyle
                    tableView.needsDisplay = true
                }
                self.originalHighlightStyle = nil
            }
        }

        private func findSiblingTableView() -> NSTableView? {
            var ancestor = superview
            var depth = 0
            while let current = ancestor, depth < 5 {
                if current is NSSplitView {
                    break
                }
                if let tableView = firstTableView(in: current) {
                    return tableView
                }
                ancestor = current.superview
                depth += 1
            }
            return nil
        }

        private func firstTableView(in root: NSView) -> NSTableView? {
            if let tableView = root as? NSTableView {
                return tableView
            }
            if let scrollView = root as? NSScrollView,
               let tableView = scrollView.documentView as? NSTableView
            {
                return tableView
            }
            for subview in root.subviews where subview !== self {
                if let tableView = firstTableView(in: subview) {
                    return tableView
                }
            }
            return nil
        }
    }
}
