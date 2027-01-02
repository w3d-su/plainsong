import SwiftUI
import UIKit

final class IOSDualPaneContainerView: UIView {
    enum Mode: Equatable { case single(IOSEditorPane), sideBySide }

    private(set) var mode: Mode = .single(.source)
    private(set) var editorView: UIView?
    private(set) var previewView: UIView?
    private let separator = UIView()
    /// Editor width fraction in side-by-side mode. Fixed for v1 — an
    /// adjustable divider is a later enhancement, not a gate.
    var editorFraction: CGFloat = 0.5

    override init(frame: CGRect) {
        super.init(frame: frame)
        separator.backgroundColor = .separator
        separator.isHidden = true
        addSubview(separator)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        nil
    }

    /// Replaces a hosted pane only when its instance changes: a document attach
    /// retarget, a provider swap, or a preview that becomes shown or hidden.
    func setPanes(editor: UIView?, preview: UIView?) {
        if editorView !== editor {
            editorView?.removeFromSuperview()
            editorView = editor
            if let editor { insertSubview(editor, belowSubview: separator) }
        }
        if previewView !== preview {
            previewView?.removeFromSuperview()
            previewView = preview
            if let preview { insertSubview(preview, belowSubview: separator) }
        }
        updateVisibility()
        setNeedsLayout()
    }

    func apply(mode: Mode) {
        guard self.mode != mode else { return }
        self.mode = mode
        updateVisibility()
        setNeedsLayout()
    }

    private func updateVisibility() {
        switch mode {
        case let .single(pane):
            editorView?.isHidden = pane != .source
            previewView?.isHidden = pane != .preview
            separator.isHidden = true
        case .sideBySide:
            editorView?.isHidden = false
            previewView?.isHidden = false
            separator.isHidden = editorView == nil || previewView == nil
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        switch mode {
        case let .single(pane):
            (pane == .source ? editorView : previewView)?.frame = bounds
            separator.frame = .zero
        case .sideBySide:
            let dividerWidth = 1.0 / max(traitCollection.displayScale, 1)
            let editorWidth = (bounds.width - dividerWidth) * editorFraction
            editorView?.frame = CGRect(x: 0, y: 0, width: editorWidth, height: bounds.height)
            previewView?.frame = CGRect(
                x: editorWidth + dividerWidth, y: 0,
                width: bounds.width - editorWidth - dividerWidth, height: bounds.height
            )
            separator.frame = CGRect(x: editorWidth, y: 0, width: dividerWidth, height: bounds.height)
        }
    }
}

/// SwiftUI bridge for the dual-pane container. `layout` flows through
/// `updateUIView` only; the hosted `UIView`s come from the scene's retained
/// cache so even a wholesale representable re-creation re-attaches the same
/// instances rather than building new ones.
struct IOSEditorPreviewContainer: UIViewRepresentable {
    let layout: IOSContentLayout
    let editorView: UIView?
    let previewView: UIView?

    func makeUIView(context _: Context) -> IOSDualPaneContainerView {
        let container = IOSDualPaneContainerView()
        container.setPanes(editor: editorView, preview: previewView)
        container.apply(mode: layout.containerMode)
        return container
    }

    func updateUIView(_ container: IOSDualPaneContainerView, context _: Context) {
        container.setPanes(editor: editorView, preview: previewView)
        container.apply(mode: layout.containerMode)
    }
}

extension IOSContentLayout {
    var containerMode: IOSDualPaneContainerView.Mode {
        switch self {
        case let .single(pane): .single(pane)
        case .sideBySide: .sideBySide
        }
    }
}

/// The document column: status chrome + banners + pane toggle + the dual-pane
/// container + keyboard bar + toolbar + sheets. Mounted as the compact NavigationStack's pushed
/// destination or the regular-width split view's detail.
struct IOSDocumentScreen: View {
    @ObservedObject var scene: IOSShellSceneState
    @ObservedObject var router: IOSShellActionRouter
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        VStack(spacing: 0) {
            if scene.chrome.hasDocument {
                IOSDocumentStatusChrome(chrome: scene.chrome)
                if let status = scene.exportStatus {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text(status).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine).accessibilityLabel(status)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.thinMaterial)
                }
                IOSDocumentStateBanner(chrome: scene.chrome, scene: scene)
                // In the navigation bar's principal slot an iPhone dropped the
                // toggle, leaving no way to reach the preview.
                IOSPaneToggle(scene: scene)
                GeometryReader { proxy in
                    IOSEditorPreviewContainer(
                        layout: scene.layout, editorView: scene.editorHostView, previewView: scene.previewHostView
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .onAppear { updateLayout(width: proxy.size.width) }
                    .onChange(of: proxy.size.width) { _, width in updateLayout(width: width) }
                    .onChange(of: horizontalSizeClass) { _, _ in updateLayout(width: proxy.size.width) }
                }
                .background { IOSAuthoringShortcutHosts(scene: scene, router: router, group: .find) }
                if scene.layout != .single(.preview) { IOSAuthoringKeyboardBar(scene: scene, router: router) }
            } else {
                IOSEmptyDocumentView(hasWorkspace: scene.chrome.hasWorkspace)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .toolbar {
            if scene.chrome.hasDocument {
                IOSAuthoringToolbarItems(scene: scene, router: router)
                ToolbarItem(placement: .topBarLeading) { IOSSettingsLink() }
            }
        }
        .sheet(item: Binding(get: { scene.presentation }, set: { if $0 == nil { scene.dismissPresentation() } })) {
            sheetContent(for: $0)
        }
        .onChange(of: scene.layout) { _, layout in
            if layout == .single(.preview) { scene.editorHostView?.endEditing(true) }
        }
        .onAppear { scene.documentScreenDidAppear() }
        .onDisappear { scene.documentScreenDidDisappear() }
    }

    private func updateLayout(width: CGFloat) {
        scene.updateLayout(prefersRegularWidth: horizontalSizeClass == .regular, contentWidth: width)
    }

    @ViewBuilder
    private func sheetContent(for presentation: IOSShellPresentation) -> some View {
        let content: AnyView? = scene.sheetContext.flatMap { context in
            switch presentation {
            case .frontmatter: scene.surfaces.makeAuthoringPanel?(.frontmatter, context)
            case .findReplace: scene.surfaces.makeAuthoringPanel?(.findReplace, context)
            case .imagePicker: scene.surfaces.makeImagePicker?(context)
            case .workspaceSearch: AnyView(IOSWorkspaceSearchSheet(scene: scene))
            }
        }
        if let content {
            content
        } else {
            NavigationStack {
                ContentUnavailableView {
                    Label("Not Available Yet", systemImage: "hammer")
                } description: {
                    Text("This panel needs a provider that isn't wired in yet.")
                }
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { scene.dismissPresentation() } } }
            }
            .presentationDetents([.medium, .large])
        }
    }
}
