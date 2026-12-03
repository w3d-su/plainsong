import AppKit
import SwiftUI

/// Registers the workspace window for export and mirrors document state onto it.
///
/// The title comes from `navigationTitle`/`navigationSubtitle`; this only owns the window
/// identifier, the proxy icon (`representedURL`), and the edited dot.
struct WindowMetadataAccessor: NSViewRepresentable {
    let representedURL: URL?
    let isDocumentEdited: Bool
    /// Shell-specific content floor. The `HStack` and split shells use different constants.
    let contentMinWidth: CGFloat
    var preferredAppearanceName: NSAppearance.Name?
    var usesFrostedWindowChrome = false
    /// Hands the hosting window to window-scoped chrome (the inspector's menu routing).
    var onWindow: (NSWindow) -> Void = { _ in }

    func makeNSView(context _: Context) -> MetadataView {
        let view = MetadataView()
        view.applyMetadata = applyMetadata(to:view:)
        return view
    }

    func updateNSView(_ nsView: MetadataView, context _: Context) {
        nsView.applyMetadata = applyMetadata(to:view:)
        nsView.applyMetadataLater()
    }

    private func applyMetadata(to window: NSWindow?, view: MetadataView) {
        guard let window else { return }
        if window.identifier != AppState.exportHTMLWorkspaceWindowIdentifier {
            window.identifier = AppState.exportHTMLWorkspaceWindowIdentifier
            NotificationCenter.default.post(name: AppState.exportHTMLWindowRegistered, object: window)
        }
        // Keep the content-independent floor on AppKit windows too (including hosted roots).
        if window.contentMinSize.width != contentMinWidth {
            window.contentMinSize = NSSize(width: contentMinWidth, height: 420)
        }
        window.representedURL = representedURL
        window.isDocumentEdited = isDocumentEdited
        applyThemeChrome(to: window, view: view)
        onWindow(window)
    }

    private static let frostedWindowBackground = NSColor(
        name: NSColor.Name("plainsong.asciiFrost.windowBackground")
    ) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        if isDark {
            return NSColor(srgbRed: 0x07 / 255.0, green: 0x0C / 255.0, blue: 0x12 / 255.0, alpha: 1.0)
        }
        return NSColor(srgbRed: 0xEE / 255.0, green: 0xF7 / 255.0, blue: 0xFB / 255.0, alpha: 1.0)
    }

    private func applyThemeChrome(to window: NSWindow, view: MetadataView) {
        let targetAppearance = preferredAppearanceName.flatMap(NSAppearance.init(named:))
        if window.appearance?.name != targetAppearance?.name {
            window.appearance = targetAppearance
        }

        if usesFrostedWindowChrome {
            view.didApplyFrostedChrome = true
            if !window.titlebarAppearsTransparent {
                window.titlebarAppearsTransparent = true
            }
            // Keep `isOpaque = true` with a matched tinted backing so macOS Liquid Glass
            // toolbar controls and window titlebar text compute crisp luminance contrast,
            // while behind-window `NSVisualEffectView` still provides desktop vibrancy.
            if !window.isOpaque {
                window.isOpaque = true
            }
            if window.backgroundColor != Self.frostedWindowBackground {
                window.backgroundColor = Self.frostedWindowBackground
            }
        } else if view.didApplyFrostedChrome {
            view.didApplyFrostedChrome = false
            if window.titlebarAppearsTransparent {
                window.titlebarAppearsTransparent = false
            }
            if !window.isOpaque {
                window.isOpaque = true
            }
            if window.backgroundColor != .windowBackgroundColor {
                window.backgroundColor = .windowBackgroundColor
            }
        }
    }

    final class MetadataView: NSView {
        var applyMetadata: ((NSWindow?, MetadataView) -> Void)?
        var didApplyFrostedChrome = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyMetadataLater()
        }

        func applyMetadataLater() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                applyMetadata?(window, self)
            }
        }
    }
}
