import AppKit
import EditorKit
import MarkdownCore
import PreviewKit
import SwiftUI

@MainActor private final class LazyPreviewBox: ObservableObject {
    private var stored: PreviewController?
    func controller(configure: (PreviewController) -> Void) -> PreviewController {
        if let stored { return stored }
        let made = PreviewController(); configure(made); stored = made; return made
    }
}

struct EditorWorkspace: View {
    @EnvironmentObject private var appState: AppState
    @StateObject private var preview = LazyPreviewBox()
    @StateObject private var scrollCoordinator = EditorPreviewScrollCoordinator()
    @State private var confirmCloseMissing = false

    var body: some View {
        let ses = appState.shownSession, ws = appState.windowState
        VStack(spacing: 0) {
            DocumentJumpBar(rootURL: appState.workspaceRootURL, fileURL: ses.fileURL,
                            relativePathInWorkspace: appState.currentDocumentRelativePathInWorkspace,
                            fileKind: ses.fileKind, isSaving: appState.registry.isSaving,
                            workspaceTree: { [appState] in appState.workspaceTree },
                            openNode: { [appState] in appState.selectWorkspaceNode(id: $0) })
                .equatable().workspaceFrameProbe("jumpBar").columnRow()
            if appState.workspaceMutationRecoveryBannerPlacement == .editor {
                WorkspaceMutationRecoveryBanner().columnRow()
            } else if let pr = ws.indeterminateFileWriteReconciliationPrompt {
                let det = pr.state == .symbolicLink ? "is now a symbolic link. Restore a regular file"
                    : pr.state == .notRegularFile ? "is not a regular file. Restore a regular file"
                    : "cannot be read. Restore read access"
                let msg = "Saved state is uncertain and the retained path \(det) at that exact path, then check again."
                NoticeBar(tone: .caution, systemImage: "exclamationmark.shield.fill", message: msg) {
                    Button("Check Again") { appState.refreshIndeterminateFileWriteReconciliation() }
                }.columnRow()
            } else if let missing = ws.missingFilePrompt {
                let detail = appState.missingFileHasEditsBeyondLastDiskText
                    ? "Your unsaved edits exist only in the editor. Closing discards them."
                    : "The editor still shows the file's last saved text, "
                    + "which is no longer on disk. Closing discards it."
                let title = "Close “\(missing.fileURL.lastPathComponent)” without saving a copy?"
                let msg = "This file is no longer on disk."
                NoticeBar(tone: .critical, systemImage: "exclamationmark.octagon.fill", message: msg) {
                    Button("Close") { confirmCloseMissing = true }
                    Button("Save Copy…") { appState.saveMissingFileCopy() }
                }.confirmationDialog(title, isPresented: $confirmCloseMissing, titleVisibility: .visible) {
                    Button("Close Without Saving", role: .destructive) { appState.closeMissingFile() }
                    Button("Save Copy…") { appState.saveMissingFileCopy() }; Button("Cancel", role: .cancel) {}
                } message: { Text(detail) }.columnRow()
            } else if ws.externalChangePrompt != nil {
                NoticeBar(
                    tone: .caution,
                    systemImage: "exclamationmark.triangle.fill",
                    message: "This file changed on disk."
                ) {
                    Button("Keep Mine") { appState.keepMineForExternallyChangedFile() }
                    Button("Reload") { appState.reloadExternallyChangedFile() }
                }.columnRow()
            }
            if let msg = appState.wysiwygFallbackMessage {
                NoticeBar(tone: .neutral, systemImage: "wand.and.stars", message: msg) {
                    Button("Dismiss") { appState.dismissWYSIWYGFallbackMessage() }
                }.columnRow()
            }
            if let notice = appState.preferences.editorThemeFallbackNotice {
                NoticeBar(tone: .caution, systemImage: "paintpalette", message: notice) {
                    Button("Dismiss") { appState.preferences.dismissEditorThemeFallbackNotice() }
                }.columnRow()
            }
            if appState.editorFindHost.ui.isBarVisible { EditorFindBar().columnRow() }; Divider()
            HStack(spacing: 0) {
                DocumentEditor(session: ses, scrollCoordinator: scrollCoordinator)
                    .environmentObject(appState).fillFrame().workspaceFrameProbe("editor").clipped().zIndex(0)
                if appState.isPreviewVisible {
                    Divider()
                    PreviewPane(
                        session: ses,
                        controller: preview.controller { [weak appState, weak scrollCoordinator] ctrl in
                            scrollCoordinator?.connect(previewController: ctrl)
                            ctrl.onPreviewScrolled = {
                                if appState?.preferences.typewriterSyncEnabled == true {
                                    scrollCoordinator?.previewScrolled(to: $0)
                                }
                            }
                            ctrl.onCheckboxToggled = {
                                appState?.setTaskCheckbox(line: $0, checked: $1, version: $2, in: $3)
                            }
                            ctrl.onLinkClicked = { appState?.openPreviewLink($0) }
                        }
                    ).fillFrame().workspaceFrameProbe("preview").clipped().zIndex(1)
                }
            }
            Divider(); WorkspaceStatusBar(session: ses).columnRow()
        }.fillFrame(.top)
    }
}

private struct DocumentEditor: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject var session: DocumentSession
    let scrollCoordinator: EditorPreviewScrollCoordinator

    var body: some View {
        let bnd = appState.editorDocumentBinding(for: session), prefs = appState.preferences
        let pres = EditorPresentationPolicy.resolve(usesWYSIWYGPresentation: appState.shouldUseWYSIWYGPresentation)
        let imgCtx = appState.sessionStateURL(for: session)?.path(percentEncoded: false)
        let thumbs = appState.editorImageThumbnailConfiguration(for: session, presentation: pres)
        let appID = "\(prefs.editorThemeIdentifier)#\(prefs.editorThemeRevision):"
            + "\(prefs.editorFontName):\(prefs.editorFontSize)"
        MarkdownEditorView(
            text: bnd.text, fileKind: session.fileKind, fontName: prefs.editorFontName,
            fontSize: CGFloat(prefs.editorFontSize), editorTheme: prefs.editorTheme,
            syntaxTheme: prefs.resolvedEditorSyntaxTheme, customTheme: prefs.selectedCustomEditorTheme,
            appearanceID: appID, showsLineNumbers: prefs.showsLineNumbers,
            focusRequestID: appState.editorFocusRequestID, documentIdentity: appState.activeEditorDocumentIdentity,
            documentBindingID: bnd.id, onDocumentBindingLifecycle: bnd.onLifecycle,
            documentSourceContract: bnd.sourceContract, navigationCommand: appState.windowState.editorNavigationCommand,
            findMatchHighlight: appState.editorFindMatchHighlight, scrollProxy: scrollCoordinator.editorProxy,
            completionWorkspace: appState.windowState.completionWorkspace,
            imageAssetInserter: appState.editorImageAssetInserter, imageAssetContextID: imgCtx,
            _developmentPresentation: pres, _developmentImageThumbnails: thumbs,
            onWYSIWYGMechanismFailure: { appState.handleWYSIWYGMechanismFailure($0) }
        ).onChange(of: appState.isPreviewVisible && prefs.typewriterSyncEnabled, initial: true) { _, on in
            scrollCoordinator.setEditorScrollForwardingEnabled(on)
        }.fillFrame()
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
        let render = { controller.render(session.currentTextChange, for: session) }
        let sync = {
            let pf = appState.preferences
            controller.setWorkspaceAssetRoot(appState.workspaceRootURL); controller.setTheme(pf.livePreviewTheme)
            controller.setAllowsRemoteImages(pf.allowsRemoteImages); controller.setLineBreaks(pf.previewLineBreaks)
            controller.setPresentedDocumentIdentifier(appState.activeEditorDocumentIdentity?.rawValue)
        }
        GeometryReader { proxy in
            ZStack {
                MarkdownPreviewWebView(controller: controller)
                if controller.remoteImageNetworkUnavailable {
                    ContentUnavailableView { Label("Preview Unavailable", systemImage: "network.slash") }
                        description: { Text(PreviewNetworkPolicyFailure.userMessage) }
                }
            }.frame(width: proxy.size.width, height: proxy.size.height)
        }.onAppear { sync(); render() }
            .onChange(of: appState.workspaceRootURL) { _, url in controller.setWorkspaceAssetRoot(url); render() }
            .onChange(of: appState.activeEditorDocumentIdentity) { _, id in
                controller.setPresentedDocumentIdentifier(id?.rawValue); render()
            }.onChange(of: appState.preferences.livePreviewTheme) { _, theme in controller.setTheme(theme) }
            .onChange(of: appState.preferences.allowsRemoteImages) { _, on in controller.setAllowsRemoteImages(on) }
            .onChange(of: appState.preferences.previewLineBreaks) { _, br in controller.setLineBreaks(br); render() }
            .task(id: ObjectIdentifier(session)) { sync(); await controller.observe(session) }
    }
}

@MainActor final class EditorPreviewScrollCoordinator: ObservableObject {
    typealias Clock = @MainActor () -> UInt64
    static let ownerDecayNanoseconds: UInt64 = 100_000_000
    let editorProxy = EditorScrollProxy()
    private weak var previewController: PreviewController?
    private(set) var previewScrollDeliveryReceipt: PreviewScrollDeliveryReceipt?
    private var claimedScrollOwner: ScrollOwner = .none, scrollOwnerDeadline: UInt64 = 0
    private var isEditorScrollForwardingEnabled = false, previewScrollRequestID: UInt64 = 0
    private var previewScrollDeliveryOverride: ((Int, Bool, String?, @escaping @MainActor (Bool) -> Void) -> Void)?
    private var now: Clock = { DispatchTime.now().uptimeNanoseconds }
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
        claimedScrollOwner = .preview; scrollOwnerDeadline = now() &+ Self.ownerDecayNanoseconds
        editorProxy.scrollToLine(line)
    }

    private func handleEditorScrollIntent(_ intent: EditorScrollIntent) {
        switch intent {
        case let .viewportChanged(line):
            guard isEditorScrollForwardingEnabled, scrollOwner != .preview else { return }
            claimedScrollOwner = .editor; scrollOwnerDeadline = now() &+ Self.ownerDecayNanoseconds
            if let ov = previewScrollDeliveryOverride {
                ov(line, false, nil) { _ in }
            } else { previewController?.scrollToLine(line, animated: false) }
        case let .navigation(line, docID):
            if scrollOwner == .preview { scrollOwnerDeadline = now() &+ Self.ownerDecayNanoseconds }
            previewScrollRequestID &+= 1; let reqID = previewScrollRequestID, owner = scrollOwner, id = docID.rawValue
            let done: @MainActor (Bool) -> Void = { [weak self] ok in
                guard let self, reqID == previewScrollRequestID else { return }
                previewScrollDeliveryReceipt = PreviewScrollDeliveryReceipt(
                    requestID: reqID, line: line, documentIdentifier: id, ownerAtDispatch: owner, succeeded: ok
                )
            }
            if let ov = previewScrollDeliveryOverride {
                ov(line, false, id, done)
            } else if let ctrl = previewController {
                ctrl.scrollToLine(line, animated: false, documentIdentifier: id, completion: done)
            } else { done(false) }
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

    enum ScrollOwner: Equatable { case editor, preview, none }
}

struct PreviewScrollDeliveryReceipt: Equatable {
    let requestID: UInt64, line: Int, documentIdentifier: String?
    let ownerAtDispatch: EditorPreviewScrollCoordinator.ScrollOwner, succeeded: Bool
}
