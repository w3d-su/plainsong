import AppKit
import SwiftUI

/// Registers the workspace window for export and mirrors document state onto it.
///
/// The title comes from `navigationTitle`/`navigationSubtitle`; this only owns the window
/// identifier, the proxy icon (`representedURL`), and the edited dot.
struct WindowMetadataAccessor: NSViewRepresentable {
    let representedURL: URL?
    let isDocumentEdited: Bool
    /// Hands the hosting window to window-scoped chrome (the inspector's menu routing).
    var onWindow: (NSWindow) -> Void = { _ in }

    func makeNSView(context _: Context) -> MetadataView {
        let view = MetadataView()
        view.update(representedURL: representedURL, isDocumentEdited: isDocumentEdited, onWindow: onWindow)
        return view
    }

    func updateNSView(_ nsView: MetadataView, context _: Context) {
        nsView.update(representedURL: representedURL, isDocumentEdited: isDocumentEdited, onWindow: onWindow)
    }

    @MainActor
    final class MetadataView: NSView {
        private var pendingURL: URL?
        private var pendingEdited = false
        private var onWindow: ((NSWindow) -> Void)?
        private weak var lastAppliedWindow: NSWindow?
        private var lastAppliedURL: URL?
        private var lastAppliedEdited: Bool?
        private var applyTask: Task<Void, Never>?

        func update(representedURL: URL?, isDocumentEdited: Bool, onWindow: @escaping (NSWindow) -> Void) {
            self.onWindow = onWindow
            let changed = pendingURL != representedURL
                || pendingEdited != isDocumentEdited
                || lastAppliedWindow !== window
                || lastAppliedURL != representedURL
                || lastAppliedEdited != isDocumentEdited
            pendingURL = representedURL
            pendingEdited = isDocumentEdited
            guard changed else { return }
            scheduleApply()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            scheduleApply()
        }

        private func scheduleApply() {
            applyTask?.cancel()
            applyTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled, let window else { return }
                applyTask = nil
                if window.identifier != AppState.exportHTMLWorkspaceWindowIdentifier {
                    window.identifier = AppState.exportHTMLWorkspaceWindowIdentifier
                    NotificationCenter.default.post(name: AppState.exportHTMLWindowRegistered, object: window)
                }
                if lastAppliedWindow !== window || lastAppliedURL != pendingURL {
                    window.representedURL = pendingURL
                }
                if lastAppliedWindow !== window || lastAppliedEdited != pendingEdited {
                    window.isDocumentEdited = pendingEdited
                }
                let windowChanged = lastAppliedWindow !== window
                lastAppliedWindow = window
                lastAppliedURL = pendingURL
                lastAppliedEdited = pendingEdited
                if windowChanged {
                    onWindow?(window)
                }
            }
        }

        deinit {
            applyTask?.cancel()
        }
    }
}
