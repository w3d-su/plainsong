import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WorkspaceCore
import WorkspaceKitIOS

struct IOSProductionFocus: Equatable {
    let identity: IOSDocumentIdentity
    let bindingID: UUID
}

/// A picker issuance carries its explicit authority; a stale completion cannot
/// turn a file selection into a directory grant or reopen a later picker.
struct IOSProductionPickerRequest: Identifiable {
    let id = UUID()
    let scope: IOSWorkspaceScope

    var contentTypes: [UTType] {
        scope == .directory ? [.folder] : [
            .plainText,
            UTType(filenameExtension: "md") ?? .plainText,
            UTType(filenameExtension: "mdx") ?? .plainText,
        ]
    }
}

/// Retained by the scene's StateObject. The existing shell and feature modules
/// consume the same facade/editor; only the facade may grant or write documents.
@MainActor
final class IOSProductionRuntime: ObservableObject {
    let controller: any IOSAppSceneControlling
    let editor: IOSSourceEditorController
    let preview: PreviewController
    let scene: IOSShellSceneState
    let authoring = IOSAuthoringController(
        findScheduler: IOSAuthoringDetachedFindScheduler(debounceNanoseconds: 120_000_000)
    )
    let images: IOSImageInsertionController
    let recovery: IOSRecoveryController?
    let conflictCopy: IOSConflictCopyCoordinator?
    let recentPresentation = IOSRecentPresentationController()
    let exporter = IOSDocumentExportController()
    let typewriter = IOSTypewriterSync()
    let performanceProbe = IOSPerformanceProbe()
    var previewThemeName = "system"
    var systemAppearanceIsDark = false
    var typewriterRequested = false

    @Published var showOpenChoices = false
    /// The presented picker sheet. SwiftUI clears it on dismissal, which
    /// happens before UIKit's delegate reports the pick.
    @Published var pickerRequest: IOSProductionPickerRequest?
    /// The issuance one terminal delegate result may still consume.
    var issuedPickerID: UUID?
    @Published var isOpening = false

    let currentGrant: () -> IOSWorkspaceGrant?
    let refreshWorkspace: @MainActor () async throws -> Void
    let openPickedURL: @MainActor (URL, IOSWorkspaceScope) async throws -> Void
    let readWorkspaceDocument: (@MainActor (IOSFileLocation) async throws -> String)?
    var hostedContextID: ObjectIdentifier?
    var hostedSheet: AnyView?
    var isShutDown = false
    var isShuttingDown = false
    var pendingOpen: (url: URL, scope: IOSWorkspaceScope)?

    private var editorObservation: (any IOSObservation)?
    private var observedBindingID: UUID?
    private var editingObserver: (any NSObjectProtocol)?
    private var isSceneActive = true
    private var readOnlyYieldedFocus: IOSProductionFocus?
    private var isReviewingCloudVersions = false
    private var inactiveFocus: IOSProductionFocus?
    private var pendingFocus: IOSProductionFocus?
    private var focusTask: Task<Void, Never>?
    private let shutdownProvider: @MainActor () async -> Bool
    private var shutdownTask: Task<Bool, Never>?
    private var disconnectObserver: IOSWindowSceneDisconnectObserver?

    init(
        controller: any IOSAppSceneControlling,
        editor: IOSSourceEditorController,
        preview: PreviewController,
        currentGrant: @escaping () -> IOSWorkspaceGrant?,
        refreshWorkspace: @escaping @MainActor () async throws -> Void,
        openPickedURL: @escaping @MainActor (URL, IOSWorkspaceScope) async throws -> Void,
        shutdown: @escaping @MainActor () async -> Bool,
        recovery: IOSRecoveryController? = nil,
        conflictCopy: IOSConflictCopyCoordinator? = nil,
        readWorkspaceDocument: (@MainActor (IOSFileLocation) async throws -> String)? = nil
    ) throws {
        guard let assets = controller.capabilities.assets else { throw IOSDocumentFailure.unavailable }
        self.controller = controller
        self.editor = editor
        self.preview = preview
        self.currentGrant = currentGrant
        self.refreshWorkspace = refreshWorkspace
        self.openPickedURL = openPickedURL
        shutdownProvider = shutdown
        self.recovery = recovery
        self.conflictCopy = conflictCopy
        self.readWorkspaceDocument = readWorkspaceDocument
        images = IOSImageInsertionController(writer: assets)
        scene = IOSShellSceneState(facade: controller)
        installSurfaces()
        editor.onViewportLine = { [weak self] in self?.typewriter.editorViewportChanged(to: $0) }
        typewriter.scrollPreview = { [weak self] in self?.preview.scrollToLine($0, animated: false) }
        typewriter.scrollEditor = { [weak self] in self?.editor.scrollToSourceLine($0) }
        preview.onPreviewScrolled = { [weak self] in self?.typewriter.previewScrolled(to: $0) }
        scene.onLayoutChange = { [weak self] in self?.applyTypewriter(layout: $0) }
        recentPresentation.bind(to: self)
        performanceProbe.target = { [weak self] in self?.performanceProbeTarget() }
    }

    func applyTypewriter(layout: IOSContentLayout) {
        typewriter.setEnabled(typewriterRequested && layout.showsPreview, editorLine: editor.topVisibleSourceLine())
    }

    func startObserving() {
        guard !isShutDown, editorObservation == nil else { return }
        if editingObserver == nil {
            editingObserver = NotificationCenter.default.addObserver(
                forName: UITextView.textDidBeginEditingNotification, object: editor.textView, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isSceneActive, self.canClaimCommandFocus else { return }
                    _ = self.scene.claimCommandFocus()
                }
            }
        }
        let currentBinding = editor.captureSnapshot()?.bindingID
        if observedBindingID != currentBinding { retireAuthoringCapture() }
        observedBindingID = currentBinding
        if let snapshot = editor.captureSnapshot() { noteNewBinding(snapshot) }
        editorObservation = editor.observe { [weak self] event in self?.handleEditorEvent(event) }
    }

    func stopObserving() {
        if let editingObserver { NotificationCenter.default.removeObserver(editingObserver) }
        editingObserver = nil
        editor.textView.isUserInteractionEnabled = true
        editorObservation?.cancel()
        editorObservation = nil
        cancelPendingFocus()
    }

    func observeSceneDisconnection(_ scene: UIWindowScene) {
        guard !isShutDown else { return }
        exporter.windowScene = scene
        if disconnectObserver == nil {
            // Strong on purpose: SwiftUI may release the scene's runtime before UIKit reports the
            // disconnection, and the final save still has to run. `shutdown()` breaks the cycle.
            disconnectObserver = IOSWindowSceneDisconnectObserver { [self] in
                await shutdownDisconnectedScene()
            }
        }
        disconnectObserver?.bind(to: scene)
    }

    /// Retries until the writer closes. Giving up would hold the process-wide writer
    /// admission, so a new scene could not open a document before the app restarts.
    func shutdownDisconnectedScene() async {
        var delay = 1
        while await !shutdown() {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            delay = min(delay * 2, 60)
        }
    }

    func shutdown() async -> Bool {
        exporter.cancel()
        conflictCopy?.cancelInFlightCopy()
        pendingOpen = nil
        retirePicker()
        recentPresentation.cancel()
        recovery?.dismiss()
        editor.textView.isUserInteractionEnabled = true
        if isShutDown { return true }
        if let shutdownTask { return await shutdownTask.value }
        isShuttingDown = true
        let task = Task { @MainActor [self] in await shutdownProvider() }
        shutdownTask = task
        let closed = await task.value
        shutdownTask = nil
        isShuttingDown = false
        if closed {
            isShutDown = true
            stopObserving()
            disconnectObserver?.stop()
            disconnectObserver = nil
            preview.invalidate()
        }
        return closed
    }

    func setSceneActive(_ active: Bool) {
        guard active != isSceneActive else { return }
        isSceneActive = active
        if active {
            defer { inactiveFocus = nil }
            restoreCommandFocusAfterReadOnlyPresentation()
            guard let current = editor.captureSnapshot() else { return }
            guard let focus = inactiveFocus else {
                if observedBindingID == current.bindingID, canClaimCommandFocus { noteNewBinding(current) }
                return
            }
            // Focus held by an older binding is not transferred to its replacement;
            // beginning to edit the source or tapping a preview task claims it.
            guard current.revision.documentID == focus.identity, current.bindingID == focus.bindingID else { return }
            _ = controller.setCommandFocus(true, expected: focus.identity, bindingID: focus.bindingID)
        } else {
            if let current = editor.captureSnapshot(), current.isFocused {
                inactiveFocus = IOSProductionFocus(identity: current.revision.documentID, bindingID: current.bindingID)
            }
            cancelPendingFocus()
            scene.releaseCommandFocus()
        }
    }

    /// The iCloud versions sheet is view-local state, so the banner reports it.
    func beginCloudVersionReview() {
        prepareForReadOnlyPresentation()
        isReviewingCloudVersions = true
    }

    func endCloudVersionReview() {
        isReviewingCloudVersions = false
        restoreCommandFocusAfterReadOnlyPresentation()
    }

    /// A read-only modal owns no source command route. Retire a yielded focus
    /// claim before releasing the route, without changing native text or Undo.
    func prepareForReadOnlyPresentation() {
        if let current = editor.captureSnapshot(), current.isFocused {
            readOnlyYieldedFocus = IOSProductionFocus(
                identity: current.revision.documentID, bindingID: current.bindingID
            )
        }
        cancelPendingFocus()
        scene.releaseCommandFocus()
        retireAuthoringCapture()
        if editor.textView.markedTextRange == nil {
            if editor.textView.isFirstResponder { editor.textView.resignFirstResponder() }
            editor.textView.isUserInteractionEnabled = false
        }
    }

    /// Every read-only modal calls this from its real dismissal. The route returns to the
    /// binding that yielded it, once no other read-only modal is up and the scene is active;
    /// a document switch or restore installs a new binding, which claims focus by itself.
    func restoreCommandFocusAfterReadOnlyPresentation() {
        guard !isReadOnlyPresentationActive else { return }
        editor.textView.isUserInteractionEnabled = true
        guard let focus = readOnlyYieldedFocus, isSceneActive else { return }
        readOnlyYieldedFocus = nil
        guard let current = editor.captureSnapshot(),
              current.revision.documentID == focus.identity, current.bindingID == focus.bindingID else { return }
        _ = controller.setCommandFocus(true, expected: focus.identity, bindingID: focus.bindingID)
    }

    /// A read-only modal or sheet released the route on purpose; neither
    /// activation nor the text view may take it back while one is up.
    private var canClaimCommandFocus: Bool {
        scene.presentation == nil && !isReadOnlyPresentationActive
    }

    var canClaimPreviewFocus: Bool {
        isSceneActive && scene.layout.showsPreview && canClaimCommandFocus &&
            !isOpening && pickerRequest == nil && !showOpenChoices && scene.presentedError == nil &&
            authoring.linkDraft == nil && !exporter.isPresented && conflictCopy?.isSaving != true
    }

    private var isReadOnlyPresentationActive: Bool {
        recovery?.isPresented == true || recentPresentation.isActive ||
            conflictCopy?.draft != nil || conflictCopy?.isSaving == true || isReviewingCloudVersions
    }
}

private extension IOSProductionRuntime {
    func handleEditorEvent(_ event: IOSSourceEditorEvent) {
        switch event {
        case let .snapshotChanged(snapshot):
            if observedBindingID != snapshot.bindingID {
                exporter.cancel()
                retireAuthoringCapture()
                isReviewingCloudVersions = false
                observedBindingID = snapshot.bindingID
                if !isSceneActive, inactiveFocus != nil, editor.textView.isFirstResponder {
                    editor.textView.resignFirstResponder()
                }
                noteNewBinding(snapshot)
            }
            queueCommandFocus(snapshot)
        case .detached:
            exporter.cancel()
            observedBindingID = nil
            isReviewingCloudVersions = false
            cancelPendingFocus()
            retireAuthoringCapture()
        }
    }

    func cancelPendingFocus() {
        focusTask?.cancel()
        focusTask = nil
        pendingFocus = nil
    }

    func noteNewBinding(_ snapshot: IOSSourceEditorSnapshot) {
        guard isSceneActive else { return }
        pendingFocus = IOSProductionFocus(identity: snapshot.revision.documentID, bindingID: snapshot.bindingID)
        queueCommandFocus(snapshot)
    }

    func queueCommandFocus(_ snapshot: IOSSourceEditorSnapshot) {
        guard isSceneActive, let expected = pendingFocus,
              snapshot.revision.documentID == expected.identity,
              snapshot.bindingID == expected.bindingID else { return }
        focusTask?.cancel()
        focusTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, isSceneActive, pendingFocus == expected,
                  let current = editor.captureSnapshot(),
                  current.revision.documentID == expected.identity,
                  current.bindingID == expected.bindingID else { return }
            pendingFocus = nil
            if !controller.setCommandFocus(true, expected: expected.identity, bindingID: expected.bindingID),
               pendingFocus == nil, isSceneActive, editor.captureSnapshot()?.bindingID == expected.bindingID
            { pendingFocus = expected }
        }
    }
}
