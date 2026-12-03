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
    var showsASCIIGlass: Bool
    /// Hands the hosting window to window-scoped chrome (the inspector's menu routing).
    var onWindow: (NSWindow) -> Void = { _ in }

    func makeNSView(context _: Context) -> MetadataView {
        let view = MetadataView()
        view.showsASCIIGlass = showsASCIIGlass
        view.applyMetadata = applyMetadata(to:)
        return view
    }

    func updateNSView(_ nsView: MetadataView, context _: Context) {
        nsView.showsASCIIGlass = showsASCIIGlass
        nsView.applyMetadata = applyMetadata(to:)
        nsView.applyMetadataLater()
    }

    private func applyMetadata(to window: NSWindow?) {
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
        onWindow(window)
    }

    final class MetadataView: NSView {
        var applyMetadata: ((NSWindow?) -> Void)?
        var showsASCIIGlass = false
        private var glassMemory: GlassMemory?
        private weak var chromedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let chromedWindow, chromedWindow !== window {
                restoreGlassChrome(on: chromedWindow)
                self.chromedWindow = nil
            }
            applyMetadataLater()
        }

        func applyGlassChrome(on window: NSWindow?) {
            if let chromedWindow, chromedWindow !== window {
                restoreGlassChrome(on: chromedWindow)
                self.chromedWindow = nil
            }
            guard let window else { return }
            chromedWindow = window
            if showsASCIIGlass {
                if glassMemory == nil {
                    glassMemory = GlassMemory(
                        isOpaque: window.isOpaque,
                        backgroundColor: window.backgroundColor,
                        titlebarAppearsTransparent: window.titlebarAppearsTransparent,
                        titlebarSeparatorStyle: window.titlebarSeparatorStyle
                    )
                }
                window.isOpaque = false
                window.backgroundColor = .clear
                window.titlebarAppearsTransparent = true
                window.titlebarSeparatorStyle = .none
            } else {
                restoreGlassChrome(on: window)
                chromedWindow = nil
            }
        }

        private func restoreGlassChrome(on window: NSWindow) {
            guard let glassMemory else { return }
            window.isOpaque = glassMemory.isOpaque
            window.backgroundColor = glassMemory.backgroundColor
            window.titlebarAppearsTransparent = glassMemory.titlebarAppearsTransparent
            window.titlebarSeparatorStyle = glassMemory.titlebarSeparatorStyle
            self.glassMemory = nil
        }

        func applyMetadataLater() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                applyMetadata?(window)
                applyGlassChrome(on: window)
            }
        }
    }
}

private struct GlassMemory {
    var isOpaque: Bool
    var backgroundColor: NSColor?
    var titlebarAppearsTransparent: Bool
    var titlebarSeparatorStyle: NSTitlebarSeparatorStyle
}
