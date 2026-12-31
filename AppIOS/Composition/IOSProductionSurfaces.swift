import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WorkspaceCore
import WorkspaceKitIOS

struct IOSProductionPickerRequest: Identifiable {
    let id = UUID(); let scope: IOSWorkspaceScope
    var contentTypes: [UTType] {
        let md = UTType(filenameExtension: "md") ?? .plainText, mdx = UTType(filenameExtension: "mdx") ?? .plainText
        return scope == .directory ? [.folder] : [.plainText, md, mdx]
    }
}

@MainActor final class IOSProductionRuntime: ObservableObject {
    private typealias Focus = (id: IOSDocumentIdentity, bid: UUID)
    let controller: any IOSAppSceneControlling, editor: IOSSourceEditorController, preview: PreviewController
    let scene: IOSShellSceneState, images: IOSImageInsertionController, recovery: IOSRecoveryController?
    let conflictCopy: IOSConflictCopyCoordinator?, recentPresentation = IOSRecentPresentationController()
    let authoring = IOSAuthoringController(
        findScheduler: IOSAuthoringDetachedFindScheduler(debounceNanoseconds: 120_000_000)
    )
    let exporter = IOSDocumentExportController(), typewriter = IOSTypewriterSync()
    let performanceProbe = IOSPerformanceProbe()
    var previewThemeName = "system", systemAppearanceIsDark = false, typewriterRequested = false
    @Published var showOpenChoices = false
    @Published var pickerRequest: IOSProductionPickerRequest?
    @Published var isOpening = false
    var issuedPickerID: UUID?, hostedContextID: ObjectIdentifier?, hostedSheet: AnyView?
    var isShutDown = false, isShuttingDown = false, pendingOpen: (url: URL, scope: IOSWorkspaceScope)?

    let currentGrant: () -> IOSWorkspaceGrant?, refreshWorkspace: @MainActor () async throws -> Void
    let openPickedURL: @MainActor (URL, IOSWorkspaceScope) async throws -> Void
    let readWorkspaceDocument: (@MainActor (IOSFileLocation) async throws -> String)?
    private var editorObs: (any IOSObservation)?, observedBid: UUID?, editingObs: (any NSObjectProtocol)?
    private var isSceneActive = true, isReviewingVersions = false
    private var readOnlyFocus: Focus?, inactiveFocus: Focus?, pendingFocus: Focus?
    private var focusTask: Task<Void, Never>?, shutdownTask: Task<Bool, Never>?, disconnectTask: Task<Void, Never>?
    private let shutdownProvider: @MainActor () async -> Bool
    private weak var observedWindowScene: UIWindowScene?
    private nonisolated(unsafe) var disconnectToken: (any NSObjectProtocol)?

    init(controller: any IOSAppSceneControlling, editor: IOSSourceEditorController, preview: PreviewController,
         currentGrant: @escaping () -> IOSWorkspaceGrant?,
         refreshWorkspace: @escaping @MainActor () async throws -> Void,
         openPickedURL: @escaping @MainActor (URL, IOSWorkspaceScope) async throws -> Void,
         shutdown: @escaping @MainActor () async -> Bool, recovery: IOSRecoveryController? = nil,
         conflictCopy: IOSConflictCopyCoordinator? = nil,
         readWorkspaceDocument: (@MainActor (IOSFileLocation) async throws -> String)? = nil) throws
    {
        guard let assets = controller.capabilities.assets else { throw IOSDocumentFailure.unavailable }
        self.controller = controller; self.editor = editor; self.preview = preview; self.currentGrant = currentGrant
        self.refreshWorkspace = refreshWorkspace; self.openPickedURL = openPickedURL; shutdownProvider = shutdown
        self.recovery = recovery; self.conflictCopy = conflictCopy; self.readWorkspaceDocument = readWorkspaceDocument
        images = IOSImageInsertionController(writer: assets); scene = IOSShellSceneState(facade: controller)
        recentPresentation.runtime = self
        installSurfaces(); editor.onViewportLine = { [weak self] in self?.typewriter.editorViewportChanged(to: $0) }
        typewriter.scrollPreview = { [weak self] in self?.preview.scrollToLine($0, animated: false) }
        typewriter.scrollEditor = { [weak self] in self?.editor.scrollToSourceLine($0) }
        preview.onPreviewScrolled = { [weak self] in self?.typewriter.previewScrolled(to: $0) }
        scene.onLayoutChange = { [weak self] in self?.applyTypewriter(layout: $0) }
        performanceProbe.target = { [weak editor, weak preview] in
            guard let ed = editor, let pr = preview, let sn = ed.captureSnapshot() else { return nil }
            return .init(textView: ed.textView, documentName: sn.document.fileURL?.lastPathComponent ?? "Untitled",
                         fileKind: String(describing: sn.document.fileKind), canWrite: sn.canWrite,
                         setHighlightObserver: { obs in ed.onHighlightApplied = obs.map { hdl in { _ in hdl() } } },
                         setRenderObserver: { pr.renderTimingObserver = $0 },
                         previewIsVisible: { pr.webView.window != nil })
        }
    }

    deinit { if let tok = disconnectToken { NotificationCenter.default.removeObserver(tok) } }

    func applyTypewriter(layout: IOSContentLayout) {
        typewriter.setEnabled(typewriterRequested && layout.showsPreview, editorLine: editor.topVisibleSourceLine())
    }

    func startObserving() {
        guard !isShutDown, editorObs == nil else { return }
        if editingObs == nil {
            editingObs = observe(UITextView.textDidBeginEditingNotification, object: editor.textView) { [weak self] in
                guard let self, isSceneActive, scene.presentation == nil, !isReadOnlyActive else { return }
                _ = scene.claimCommandFocus()
            }
        }
        let cur = editor.captureSnapshot(); if observedBid != cur?.bindingID { clearAuthoring() }
        observedBid = cur?.bindingID
        if let sn = cur, isSceneActive { pendingFocus = (sn.revision.documentID, sn.bindingID); queueCommandFocus(sn) }
        editorObs = editor.observe { [weak self] in self?.handleEditorEvent($0) }
    }

    func stopObserving() {
        if let obs = editingObs { NotificationCenter.default.removeObserver(obs) }; editingObs = nil
        editor.textView.isUserInteractionEnabled = true; editorObs?.cancel(); editorObs = nil
        focusTask?.cancel(); focusTask = nil; pendingFocus = nil
    }

    func observeDisconnect(_ sc: UIWindowScene) {
        guard !isShutDown else { return }; exporter.windowScene = sc
        guard observedWindowScene !== sc else { return }; clearDisconnect(); observedWindowScene = sc
        disconnectToken = observe(UIScene.didDisconnectNotification, object: sc) { [weak self] in
            guard let self, disconnectTask == nil else { return }
            disconnectTask = Task { [weak self] in await self?.shutdownDisconnectedScene() }
        }
    }

    func shutdownDisconnectedScene() async {
        var delay = 1
        for _ in 0 ..< 12 {
            if await shutdown() { return }; do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            delay = min(delay * 2, 60)
        }
    }

    func shutdown() async -> Bool {
        exporter.cancel(); conflictCopy?.cancelInFlightCopy(); pendingOpen = nil; pickerRequest = nil
        issuedPickerID = nil; recentPresentation.cancel(); recovery?.dismiss()
        editor.textView.isUserInteractionEnabled = true
        if isShutDown { return true }; if let shutdownTask { return await shutdownTask.value }
        isShuttingDown = true; let task = Task { @MainActor [self] in await shutdownProvider() }; shutdownTask = task
        let closed = await task.value; shutdownTask = nil; isShuttingDown = false
        if closed { isShutDown = true; stopObserving(); clearDisconnect(); preview.invalidate() }; return closed
    }

    func setSceneActive(_ active: Bool) {
        guard active != isSceneActive else { return }; isSceneActive = active
        if active {
            defer { inactiveFocus = nil }; restoreCommandFocusAfterReadOnlyPresentation()
            guard let cur = editor.captureSnapshot() else { return }
            if let fc = inactiveFocus, cur.revision.documentID == fc.id, cur.bindingID == fc.bid {
                _ = controller.setCommandFocus(true, expected: fc.id, bindingID: fc.bid)
            } else if inactiveFocus == nil, observedBid == cur.bindingID, scene.presentation == nil, !isReadOnlyActive {
                pendingFocus = (cur.revision.documentID, cur.bindingID); queueCommandFocus(cur)
            }
        } else {
            if let sn = editor.captureSnapshot(),
               sn.isFocused { inactiveFocus = (sn.revision.documentID, sn.bindingID) }
            focusTask?.cancel(); focusTask = nil; pendingFocus = nil; scene.releaseCommandFocus()
        }
    }

    func beginCloudVersionReview() {
        prepareForReadOnlyPresentation(); isReviewingVersions = true
    }

    func endCloudVersionReview() {
        isReviewingVersions = false; restoreCommandFocusAfterReadOnlyPresentation()
    }

    func prepareForReadOnlyPresentation() {
        if let sn = editor.captureSnapshot(), sn.isFocused { readOnlyFocus = (sn.revision.documentID, sn.bindingID) }
        focusTask?.cancel(); focusTask = nil; pendingFocus = nil; scene.releaseCommandFocus(); clearAuthoring()
        if editor.textView.markedTextRange == nil {
            if editor.textView.isFirstResponder { editor.textView.resignFirstResponder() }
            editor.textView.isUserInteractionEnabled = false
        }
    }

    func restoreCommandFocusAfterReadOnlyPresentation() {
        guard !isReadOnlyActive else { return }; editor.textView.isUserInteractionEnabled = true
        guard let fc = readOnlyFocus, isSceneActive else { return }; readOnlyFocus = nil
        if let cur = editor.captureSnapshot(), cur.revision.documentID == fc.id, cur.bindingID == fc.bid {
            _ = controller.setCommandFocus(true, expected: fc.id, bindingID: fc.bid)
        }
    }

    private func observe(_ name: Notification.Name, object: AnyObject,
                         _ body: @escaping @MainActor () -> Void) -> any NSObjectProtocol
    {
        NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { _ in
            MainActor.assumeIsolated(body)
        }
    }

    private func clearDisconnect() {
        disconnectTask?.cancel(); disconnectTask = nil; observedWindowScene = nil
        if let tok = disconnectToken { NotificationCenter.default.removeObserver(tok) }; disconnectToken = nil
    }

    private var isReadOnlyActive: Bool {
        recovery?.isPresented == true || recentPresentation.gate.presentationID != nil ||
            conflictCopy?.draft != nil || conflictCopy?.isSaving == true || isReviewingVersions
    }

    private func handleEditorEvent(_ event: IOSSourceEditorEvent) {
        switch event {
        case let .snapshotChanged(sn):
            if observedBid != sn.bindingID {
                exporter.cancel(); clearAuthoring(); isReviewingVersions = false; observedBid = sn.bindingID
                if !isSceneActive, inactiveFocus != nil, editor.textView.isFirstResponder {
                    editor.textView.resignFirstResponder()
                }
                if isSceneActive { pendingFocus = (sn.revision.documentID, sn.bindingID) }
            }
            queueCommandFocus(sn)
        case .detached:
            exporter.cancel(); observedBid = nil; isReviewingVersions = false
            focusTask?.cancel(); focusTask = nil; pendingFocus = nil; clearAuthoring()
        }
    }

    private func queueCommandFocus(_ sn: IOSSourceEditorSnapshot) {
        guard isSceneActive, let exp = pendingFocus, sn.revision.documentID == exp.id,
              sn.bindingID == exp.bid else { return }
        focusTask?.cancel()
        focusTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, isSceneActive, pendingFocus?.id == exp.id, pendingFocus?.bid == exp.bid,
                  let cur = editor.captureSnapshot(), cur.revision.documentID == exp.id,
                  cur.bindingID == exp.bid else { return }
            pendingFocus = nil
            if !controller.setCommandFocus(true, expected: exp.id, bindingID: exp.bid),
               pendingFocus == nil, isSceneActive, editor.captureSnapshot()?.bindingID == exp.bid { pendingFocus = exp }
        }
    }
}

extension IOSProductionRuntime {
    var canStartModal: Bool {
        !isShutDown && !isShuttingDown && !isOpening && pickerRequest == nil
    }

    func requestPicker(scope: IOSWorkspaceScope) {
        guard canStartModal else { return }; if recentPresentation.redirectPicker(scope) { return }
        scene.dismissPresentation(); authoring.linkDraft = nil
        let req = IOSProductionPickerRequest(scope: scope); issuedPickerID = req.id; pickerRequest = req
    }

    func pickerPresentationEnded(_ id: UUID) {
        if pickerRequest?.id == id { pickerRequest = nil }
    }

    @discardableResult func completePicker(_ req: IOSProductionPickerRequest, urls: [URL]) -> Task<Void, Never>? {
        guard !isShuttingDown, issuedPickerID == req.id else { return nil }; pickerRequest = nil; issuedPickerID = nil
        guard urls.count == 1, let url = urls.first, !isOpening else { return nil }
        isOpening = true; return Task { await performOpen(url, scope: req.scope) }
    }

    func openURL(_ url: URL) async {
        recovery?.dismiss(); pickerRequest = nil; issuedPickerID = nil; showOpenChoices = false
        recentPresentation.cancel(); clearAuthoring(); guard !isShutDown, !isShuttingDown else { return }
        if isOpening { pendingOpen = (url, .singleFile); return }
        isOpening = true; await performOpen(url, scope: .singleFile)
    }

    func installSurfaces() {
        let onAuthDismiss: () -> Void = { [weak self] in self?.clearAuthoring(dismiss: false) }
        scene.surfaces = IOSShellFeatureSurfaces(
            authoring: authoring, imageInsertion: images,
            makeEditorView: { [editor] in $0 === editor ? editor.textView : nil },
            makePreviewView: { [preview] in
                guard $0 === preview else { return nil }; preview.activate(); return preview.webView
            },
            makeImagePicker: { [weak self] ctx in
                guard let self, ctx.editor === editor, let dst = ctx.destination, let gr = ctx.grant else { return nil }
                if hostedContextID == ObjectIdentifier(ctx), let hostedSheet { return hostedSheet }
                let reqDir: () -> Void = { [weak self] in self?.requestPicker(scope: .directory) }
                let ses = IOSImageInsertionSession(controller: images, editor: editor, destination: dst, grant: gr,
                                                   onRequestDirectoryGrant: reqDir)
                return hostSheet(ctx, "Insert Image", onDismiss: { ses.teardown() },
                                 content: { IOSImageInsertionView(session: ses) })
            },
            currentGrant: currentGrant,
            makeAuthoringPanel: { [weak self] panel, ctx in
                guard let self, ctx.editor === editor else { return nil }
                let title = panel == .frontmatter ? "Frontmatter" : "Find and Replace"
                return hostSheet(ctx, title, onDismiss: onAuthDismiss, content: {
                    if panel == .frontmatter {
                        return AnyView(IOSAuthoringFrontmatterPanel(controller: self.authoring, editor: self.editor))
                    }
                    self.authoring.perform(.find, using: self.editor)
                    return AnyView(IOSAuthoringFindBar(controller: self.authoring, editor: self.editor))
                })
            },
            readWorkspaceDocument: readWorkspaceDocument,
            resolveConflictCopy: conflictCopy == nil ? nil : { [weak self] in
                guard let self, canStartModal, recovery?.isPresented != true,
                      !recentPresentation.isActive, let cp = conflictCopy else { return }
                prepareForReadOnlyPresentation(); _ = cp.requestSaveCopy()
            },
            refreshWorkspace: { [weak self] in
                guard let self else { return }
                Task {
                    do { try await self.refreshWorkspace() } catch is CancellationError {} catch {
                        self.scene.showError("Couldn't Refresh", IOSOperationFeedback.message(for: error))
                    }
                }
            },
            openWorkspace: { [weak self] in self?.showOpenChoices = true },
            exportDocument: { [weak self] in self?.beginExport($0) }
        )
    }

    func clearAuthoring(dismiss: Bool = true) {
        if dismiss { scene.dismissPresentation(); hostedContextID = nil; hostedSheet = nil }
        authoring.linkDraft = nil; authoring.stopObservingFrontmatter(); authoring.findScheduler.cancel()
        authoring.replaceAllTask?.cancel(); authoring.replaceAllTask = nil; authoring.find = IOSFindModel()
    }

    private func performOpen(_ url: URL, scope: IOSWorkspaceScope) async {
        defer { isOpening = false; recentPresentation.presenter?.reload() }
        var req = (url: url, scope: scope), first = true
        while !isShutDown, !isShuttingDown {
            let op = Task { @MainActor [req] in
                try Task.checkCancellation(); try await self.openPickedURL(req.url, req.scope)
            }
            do {
                if first {
                    try await withTaskCancellationHandler { try await op.value } onCancel: { op.cancel() }
                } else { try await op.value }
                if pendingOpen == nil, !first || !Task.isCancelled, !isShuttingDown, !isShutDown,
                   req.scope == .singleFile, controller.snapshot.document != nil { scene.navigateToDocument() }
            } catch is CancellationError {} catch {
                if pendingOpen == nil { scene.showError("Couldn't Open", IOSOperationFeedback.message(for: error)) }
            }
            guard let next = pendingOpen else { break }; pendingOpen = nil; req = next; first = false
        }
    }

    private func hostSheet(_ ctx: IOSShellSheetContext, _ title: String, onDismiss: @escaping () -> Void,
                           content: () -> some View) -> AnyView
    {
        let id = ObjectIdentifier(ctx); if hostedContextID == id, let hostedSheet { return hostedSheet }
        _ = scene.claimCommandFocus()
        ctx.onDismiss { [weak self] in
            onDismiss(); if self?.hostedContextID == id { self?.hostedContextID = nil; self?.hostedSheet = nil }
        }
        let body = content()
        let view = AnyView(NavigationStack {
            ScrollView { body.padding() }.scrollDismissesKeyboard(.interactively).navigationTitle(title)
                .iosToolbarDone { [weak self] in self?.scene.dismissPresentation() }
        }.presentationDetents([.medium, .large]).presentationDragIndicator(.visible))
        hostedContextID = id; hostedSheet = view; return view
    }
}
