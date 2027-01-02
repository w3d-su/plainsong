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
                relativePathInWorkspace: appState.currentDocumentRelativePathInWorkspace,
                fileKind: appState.shownSession.fileKind,
                isSaving: appState.registry.isSaving,
                workspaceTree: { [appState] in appState.workspaceTree },
                openNode: { [appState] in appState.selectWorkspaceNode(id: $0) }
            )
            .equatable()
            .workspaceFrameProbe("jumpBar")
            .columnRow()

            if appState.workspaceMutationRecoveryBannerPlacement == .editor {
                WorkspaceMutationRecoveryBanner().columnRow()
            } else if appState.windowState.indeterminateFileWriteReconciliationPrompt != nil {
                FileWriteReconciliationBanner().columnRow()
            } else if appState.windowState.missingFilePrompt != nil {
                MissingFileBanner().columnRow()
            } else if appState.windowState.externalChangePrompt != nil {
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
            WorkspaceStatusBar(session: appState.shownSession).columnRow()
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
        controller.onPreviewScrolled = { line in
            guard appState.preferences.typewriterSyncEnabled else { return }
            scrollCoordinator.previewScrolled(to: line)
        }
        controller.onCheckboxToggled = { line, checked, version, session in
            appState.setTaskCheckbox(
                line: line, checked: checked, version: version, in: session,
                editor: scrollCoordinator.editorCommandProxy
            )
        }
        controller.onLinkClicked = { appState.openPreviewLink($0) }
    }
}

private struct DocumentEditor: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var session: DocumentSession
    let isPreviewVisible: Bool
    let usesWYSIWYGPresentation: Bool
    let scrollCoordinator: EditorPreviewScrollCoordinator

    var body: some View {
        let editorBinding = appState.editorDocumentBinding(for: session)
        let presentation = EditorPresentationPolicy.resolve(usesWYSIWYGPresentation: usesWYSIWYGPresentation)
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
            navigationCommand: appState.windowState.editorNavigationCommand,
            findMatchHighlight: appState.editorFindMatchHighlight,
            scrollProxy: scrollCoordinator.editorProxy,
            commandProxy: scrollCoordinator.editorCommandProxy,
            completionWorkspace: appState.windowState.completionWorkspace,
            imageAssetInserter: appState.editorImageAssetInserter,
            imageAssetContextID: appState.sessionStateURL(for: session)?.path(percentEncoded: false),
            _developmentPresentation: presentation,
            _developmentImageThumbnails: appState.editorImageThumbnailConfiguration(
                for: session, presentation: presentation
            ),
            onWYSIWYGMechanismFailure: { appState.handleWYSIWYGMechanismFailure($0) }
        )
        .onAppear { syncScrollForwarding(
            isVisible: isPreviewVisible,
            enabled: appState.preferences.typewriterSyncEnabled
        ) }
        .onChange(of: isPreviewVisible) { _, visible in
            syncScrollForwarding(isVisible: visible, enabled: appState.preferences.typewriterSyncEnabled)
        }
        .onChange(of: appState.preferences.typewriterSyncEnabled) { _, enabled in
            syncScrollForwarding(isVisible: isPreviewVisible, enabled: enabled)
        }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
    }

    private func syncScrollForwarding(isVisible: Bool, enabled: Bool) {
        scrollCoordinator.setEditorScrollForwardingEnabled(isVisible && enabled)
    }
}

enum EditorPresentationPolicy {
    static func resolve(usesWYSIWYGPresentation: Bool) -> MarkdownEditorDevelopmentPresentation {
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
            syncController()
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
        .onChange(of: appState.preferences.livePreviewTheme) { _, theme in controller.setTheme(theme) }
        .onChange(of: appState.preferences.allowsRemoteImages) { _, allows in controller.setAllowsRemoteImages(allows) }
        .onChange(of: appState.preferences.previewLineBreaks) { _, lineBreaks in
            controller.setLineBreaks(lineBreaks)
            controller.render(session.currentTextChange, for: session)
        }
        .task(id: ObjectIdentifier(session)) {
            syncController()
            await controller.observe(session)
        }
    }

    private func syncController() {
        controller.setWorkspaceAssetRoot(appState.previewAssetRootURL)
        controller.setTheme(appState.preferences.livePreviewTheme)
        controller.setAllowsRemoteImages(appState.preferences.allowsRemoteImages)
        controller.setLineBreaks(appState.preferences.previewLineBreaks)
        controller.setPresentedDocumentIdentifier(appState.activeEditorDocumentIdentity?.rawValue)
    }
}

@MainActor
final class EditorPreviewScrollCoordinator: ObservableObject {
    /// Monotonic nanoseconds.
    typealias Clock = @MainActor () -> UInt64
    /// The scroll-owner token decays this long after its last claim (project-reference.md §8).
    static let ownerDecayNanoseconds: UInt64 = 100_000_000
    let editorProxy = EditorScrollProxy()
    /// The editor's command proxy, so a preview checkbox click becomes a native edit there.
    let editorCommandProxy = EditorCommandProxy()
    private weak var previewController: PreviewController?
    private(set) var previewScrollDeliveryReceipt: PreviewScrollDeliveryReceipt?
    private var claimedScrollOwner: ScrollOwner = .none
    private var scrollOwnerDeadline: UInt64 = 0
    private var isEditorScrollForwardingEnabled = false
    private var previewScrollRequestID: UInt64 = 0
    private var previewScrollDeliveryOverride: ((Int, Bool, String?, @escaping @MainActor (Bool) -> Void) -> Void)?
    private var now: Clock = { DispatchTime.now().uptimeNanoseconds }

    /// The owner claimed within the last `ownerDecayNanoseconds`, else `.none`. A timestamp
    /// comparison: scroll events arrive once per frame, and a decay `Task` per event was
    /// the cost this replaces.
    var scrollOwner: ScrollOwner {
        now() < scrollOwnerDeadline ? claimedScrollOwner : .none
    }

    #if DEBUG
        weak static var latestDebugInstance: EditorPreviewScrollCoordinator?
        var previewControllerForTesting: PreviewController? {
            previewController
        }
    #endif

    init() {
        editorProxy.onScrollIntent = { [weak self] in self?.handleEditorScrollIntent($0) }
        #if DEBUG
            Self.latestDebugInstance = self
        #endif
    }

    func connect(previewController: PreviewController) {
        self.previewController = previewController
    }

    func setEditorScrollForwardingEnabled(_ isEnabled: Bool) {
        isEditorScrollForwardingEnabled = isEnabled
    }

    func previewScrolled(to line: Int) {
        guard scrollOwner != .editor else { return }
        setScrollOwner(.preview)
        editorProxy.scrollToLine(line)
    }

    private func handleEditorScrollIntent(_ intent: EditorScrollIntent) {
        switch intent {
        case let .viewportChanged(line):
            guard isEditorScrollForwardingEnabled, scrollOwner != .preview else { return }
            setScrollOwner(.editor)
            if let override = previewScrollDeliveryOverride {
                override(line, false, nil) { _ in }
            } else {
                previewController?.scrollToLine(line, animated: false)
            }
        case let .navigation(line, documentIdentity):
            if scrollOwner == .preview { setScrollOwner(.preview) }
            deliverNavigationScroll(to: line, documentIdentifier: documentIdentity.rawValue)
        }
    }

    private func deliverNavigationScroll(to line: Int, documentIdentifier: String) {
        previewScrollRequestID &+= 1
        let requestID = previewScrollRequestID
        let ownerAtDispatch = scrollOwner
        let completion: @MainActor (Bool) -> Void = { [weak self] succeeded in
            guard let self, requestID == previewScrollRequestID else { return }
            previewScrollDeliveryReceipt = PreviewScrollDeliveryReceipt(
                requestID: requestID, line: line, documentIdentifier: documentIdentifier,
                ownerAtDispatch: ownerAtDispatch, succeeded: succeeded
            )
        }
        if let override = previewScrollDeliveryOverride {
            override(line, false, documentIdentifier, completion)
        } else if let previewController {
            previewController.scrollToLine(
                line, animated: false, documentIdentifier: documentIdentifier, completion: completion
            )
        } else {
            completion(false)
        }
    }

    func installPreviewScrollDeliveryOverrideForTesting(
        _ delivery: @escaping (Int, Bool, String?, @escaping @MainActor (Bool) -> Void) -> Void
    ) {
        previewScrollDeliveryOverride = delivery
    }

    func installClockForTesting(_ clock: @escaping Clock) {
        now = clock
    }

    private func setScrollOwner(_ owner: ScrollOwner) {
        claimedScrollOwner = owner
        scrollOwnerDeadline = now() &+ Self.ownerDecayNanoseconds
    }

    enum ScrollOwner: Equatable { case editor, preview, none }
}

struct PreviewScrollDeliveryReceipt: Equatable {
    let requestID: UInt64
    let line: Int
    let documentIdentifier: String?
    let ownerAtDispatch: EditorPreviewScrollCoordinator.ScrollOwner
    let succeeded: Bool
}
