import AppKit
import EditorKit
import MarkdownCore
import PreviewKit
import SwiftUI

/// Document column: jump bar, notices, Find bar, editor (+ preview), status bar.
struct EditorWorkspace: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var preview = LazyPreviewController()
    @StateObject private var scrollCoordinator = EditorPreviewScrollCoordinator()

    var body: some View {
        VStack(spacing: 0) {
            DocumentJumpBar(
                rootURL: appState.workspaceRootURL,
                fileURL: appState.shownSession.fileURL,
                fileKind: appState.shownSession.fileKind,
                isSaving: appState.isSaving,
                workspaceTree: { [appState] in appState.workspaceTree },
                openNode: { [appState] in appState.selectWorkspaceNode(id: $0) }
            )
            .workspaceFrameProbe("jumpBar")
            .columnRow()

            if appState.workspaceMutationRecoveryBannerPlacement == .editor {
                WorkspaceMutationRecoveryBanner().columnRow()
            } else if appState.indeterminateFileWriteReconciliationPrompt != nil {
                FileWriteReconciliationBanner().columnRow()
            } else if appState.missingFilePrompt != nil {
                MissingFileBanner().columnRow()
            } else if appState.externalChangePrompt != nil {
                ExternalChangeBanner().columnRow()
            }

            if let fallbackMessage = appState.wysiwygFallbackMessage {
                WYSIWYGFallbackBanner(message: fallbackMessage).columnRow()
            }

            if let themeNotice = appState.preferences.editorThemeFallbackNotice {
                EditorThemeFallbackBanner(message: themeNotice).columnRow()
            }

            if appState.editorFindHost.ui.isBarVisible {
                EditorFindBar().columnRow()
            }

            Divider()

            HStack(spacing: 0) {
                DocumentEditor(
                    session: appState.shownSession,
                    isPreviewVisible: appState.isPreviewVisible,
                    usesWYSIWYGPresentation: appState.shouldUseWYSIWYGPresentation,
                    scrollCoordinator: scrollCoordinator
                )
                .environmentObject(appState)
                // No minimum: a window narrower than Split squeezes both panes evenly, and a
                // short window shortens them.
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .workspaceFrameProbe("editor")
                .clipped()
                .zIndex(0)

                if appState.isPreviewVisible {
                    Divider()

                    PreviewPane(
                        session: appState.shownSession,
                        controller: preview.controller { [appState, scrollCoordinator] controller in
                            Self.configure(controller, appState: appState, scrollCoordinator: scrollCoordinator)
                        }
                    )
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .workspaceFrameProbe("preview")
                    .clipped()
                    .zIndex(1)
                }
            }

            Divider()

            WorkspaceStatusBar(session: appState.shownSession)
                .columnRow()
        }
        // Top-aligned: in a window shorter than the chrome, the status bar leaves first.
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity, alignment: .top)
    }

    /// Wires a controller created on the first preview show (`LazyPreviewController`).
    /// Closures that outlive this body (the controller's callbacks, the jump bar's AppKit
    /// menu targets) capture `appState` and the coordinator, never `self`: a copy of this
    /// view holds the `@StateObject` storage, so capturing it retains the controller and its
    /// web view from the controller itself, and from any removed view still autoreleased.
    /// Static, so it cannot capture `self` by accident.
    private static func configure(
        _ controller: PreviewController,
        appState: AppState,
        scrollCoordinator: EditorPreviewScrollCoordinator
    ) {
        scrollCoordinator.connect(previewController: controller)
        // Closing the window invalidates this controller (§6.2 step 5).
        WindowPreviewControllers.register(controller, for: appState.windowState)

        controller.onPreviewScrolled = { line in
            guard appState.preferences.typewriterSyncEnabled else { return }
            scrollCoordinator.previewScrolled(to: line)
        }
        controller.onCheckboxToggled = { line, checked, version, session in
            appState.setTaskCheckbox(
                line: line,
                checked: checked,
                version: version,
                in: session,
                editor: scrollCoordinator.editorCommandProxy
            )
        }
        controller.onLinkClicked = { href in
            appState.openPreviewLink(href)
        }
    }
}

private struct DocumentEditor: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var session: DocumentSession
    let isPreviewVisible: Bool
    let usesWYSIWYGPresentation: Bool
    let scrollCoordinator: EditorPreviewScrollCoordinator

    var body: some View {
        // A closing window's views can be evaluated once more after its façade switched to the
        // empty document (SwiftUI may update a child before its parent drops it). The editor
        // only shows a document with a file (`hasOpenDocument`), so that pass must bind nothing:
        // a binding would keep the blank in the registry's `.editorBindings` inventory, where
        // Save Copy and export refuse it and WD7 no longer sees an empty window (PR D2).
        if session.fileURL == nil {
            Color.clear
        } else {
            editor
        }
    }

    @ViewBuilder
    private var editor: some View {
        let editorBinding = appState.editorDocumentBinding(for: session)
        let presentation = EditorPresentationPolicy.resolve(
            usesWYSIWYGPresentation: usesWYSIWYGPresentation
        )

        MarkdownEditorView(
            text: editorBinding.text,
            fileKind: session.fileKind,
            fontName: appState.preferences.editorFontName,
            fontSize: CGFloat(appState.preferences.editorFontSize),
            editorTheme: appState.preferences.editorTheme,
            syntaxTheme: appState.preferences.resolvedEditorSyntaxTheme,
            customTheme: appState.preferences.selectedCustomEditorTheme,
            appearanceID: appState.preferences.editorAppearanceID,
            showsLineNumbers: appState.preferences.showsLineNumbers,
            focusRequestID: appState.editorFocusRequestID,
            documentIdentity: appState.activeEditorDocumentIdentity,
            documentBindingID: editorBinding.id,
            onDocumentBindingLifecycle: editorBinding.onLifecycle,
            documentSourceContract: editorBinding.sourceContract,
            navigationCommand: appState.editorNavigationCommand,
            findMatchHighlight: appState.editorFindMatchHighlight,
            scrollProxy: scrollCoordinator.editorProxy,
            commandProxy: scrollCoordinator.editorCommandProxy,
            completionWorkspace: appState.completionWorkspace,
            imageAssetInserter: appState.editorImageAssetInserter,
            imageAssetContextID: appState.sessionStateURL(for: session)?.path(percentEncoded: false),
            _developmentPresentation: presentation,
            _developmentImageThumbnails: appState.editorImageThumbnailConfiguration(
                for: session,
                presentation: presentation
            ),
            onWYSIWYGMechanismFailure: { reason in
                appState.handleWYSIWYGMechanismFailure(reason)
            }
        )
        .onAppear {
            scrollCoordinator
                .setEditorScrollForwardingEnabled(isPreviewVisible && appState.preferences.typewriterSyncEnabled)
        }
        .onChange(of: isPreviewVisible) { _, isVisible in
            scrollCoordinator.setEditorScrollForwardingEnabled(isVisible && appState.preferences.typewriterSyncEnabled)
        }
        .onChange(of: appState.preferences.typewriterSyncEnabled) { _, isEnabled in
            scrollCoordinator.setEditorScrollForwardingEnabled(isPreviewVisible && isEnabled)
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
    }
}

enum EditorPresentationPolicy {
    static func resolve(
        usesWYSIWYGPresentation: Bool
    ) -> MarkdownEditorDevelopmentPresentation {
        usesWYSIWYGPresentation ? .inlineFoldRevealWithLinkFolding : .source
    }
}

private struct PreviewPane: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var session: DocumentSession
    @ObservedObject var controller: PreviewController

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                MarkdownPreviewWebView(controller: controller) { [weak appState, weak session] window in
                    guard let session, let writer = appState?.previewUndoWriter(for: session) else { return nil }
                    return EditorSelectionProbe.previewUndoTarget(in: window, writer: writer)
                }
                if controller.remoteImageNetworkUnavailable {
                    ContentUnavailableView {
                        Label("Preview Unavailable", systemImage: "network.slash")
                    } description: {
                        Text(PreviewNetworkPolicyFailure.userMessage)
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .onAppear {
            controller.setWorkspaceAssetRoot(appState.previewAssetRootURL)
            controller.setTheme(appState.preferences.livePreviewTheme)
            controller.setAllowsRemoteImages(appState.preferences.allowsRemoteImages)
            controller.setLineBreaks(appState.preferences.previewLineBreaks)
            controller.setPresentedDocumentIdentifier(appState.activeEditorDocumentIdentity?.rawValue)
            controller.render(session.currentTextChange, for: session)
        }
        .onChange(of: appState.previewAssetRootURL) { _, rootURL in
            controller.setWorkspaceAssetRoot(rootURL)
            controller.render(session.currentTextChange, for: session)
        }
        .onChange(of: appState.activeEditorDocumentIdentity) { _, identity in
            controller.setPresentedDocumentIdentifier(identity?.rawValue)
            controller.render(session.currentTextChange, for: session)
        }
        .onChange(of: appState.preferences.livePreviewTheme) { _, theme in
            controller.setTheme(theme)
        }
        .onChange(of: appState.preferences.allowsRemoteImages) { _, allowsRemoteImages in
            controller.setAllowsRemoteImages(allowsRemoteImages)
        }
        .onChange(of: appState.preferences.previewLineBreaks) { _, lineBreaks in
            controller.setLineBreaks(lineBreaks)
            controller.render(session.currentTextChange, for: session)
        }
        .task(id: ObjectIdentifier(session)) {
            controller.setWorkspaceAssetRoot(appState.previewAssetRootURL)
            controller.setTheme(appState.preferences.livePreviewTheme)
            controller.setAllowsRemoteImages(appState.preferences.allowsRemoteImages)
            controller.setLineBreaks(appState.preferences.previewLineBreaks)
            controller.setPresentedDocumentIdentifier(appState.activeEditorDocumentIdentity?.rawValue)
            await controller.observe(session)
        }
    }
}
