import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKitContracts
import SwiftUI
import UIKit
import WorkspaceCore
import WorkspaceKitIOS

/// Per-scene shell state. Created once per scene by composition (13) or by
/// test/preview harnesses with fakes; never app-global. Owns navigation,
/// layout, presentation and the deduplicated chrome projection; every
/// document/workspace/write operation delegates to the frozen facade.
@MainActor
final class IOSShellSceneState: ObservableObject {
    let facade: any IOSAppSceneControlling
    var surfaces: IOSShellFeatureSurfaces

    @Published private(set) var chrome: IOSShellChromeSnapshot
    @Published private(set) var workspaceSnapshot: IOSWorkspaceSnapshot?
    @Published private(set) var layout: IOSContentLayout
    /// Fires only after init, when the panes actually change visibility.
    var onLayoutChange: ((IOSContentLayout) -> Void)?
    @Published var preferredPane: IOSEditorPane = .source
    @Published private(set) var presentation: IOSShellPresentation?
    @Published var navigationPath: [IOSShellRoute] = []
    @Published var selectedEntryID: IOSWorkspaceEntry.ID?
    @Published var presentedError: IOSShellError?
    /// Non-nil while an export is preparing a file. The shell does not export.
    @Published var exportStatus: String?
    let workspaceSearch = IOSWorkspaceSearchController()
    var workspaceSearchActivation: Task<Void, Never>?
    var isActivatingWorkspaceSearch = false

    /// Latest observed editor snapshot. Read at action time, never published
    /// per keystroke — chrome carries the deduplicated projection instead.
    private(set) var editorSnapshot: IOSSourceEditorSnapshot?
    private(set) var sceneSnapshot: IOSAppSceneSnapshot
    private(set) var sheetContext: IOSShellSheetContext?
    let hostedViews = IOSSceneHostedViews()
    lazy var actionRouter = IOSShellActionRouter(scene: self)

    private var facadeObservation: (any IOSObservation)?
    private var editorObservation: (any IOSObservation)?
    private var workspaceObservation: (any IOSObservation)?
    private var observedEditorID: ObjectIdentifier?
    private var isObserving = false
    private var documentScreenMountCount = 0

    init(facade: any IOSAppSceneControlling, surfaces: IOSShellFeatureSurfaces = IOSShellFeatureSurfaces()) {
        self.facade = facade
        self.surfaces = surfaces
        sceneSnapshot = facade.snapshot
        workspaceSnapshot = facade.snapshot.workspace
        chrome = IOSShellChromeSnapshot(scene: facade.snapshot, editor: nil)
        layout = .single(.source)
    }

    /// Called by the root view's onAppear. Idempotent.
    func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        editorSnapshot = facade.capabilities.editor?.captureSnapshot()
        facadeObservation = facade.observe { [weak self] in self?.apply(sceneSnapshot: $0) }
        workspaceObservation?.cancel()
        workspaceObservation = facade.capabilities.workspace?.observe { [weak self] in
            self?.handle(workspaceEvent: $0)
        }
        observeEditorIfNeeded()
        republishChrome()
    }

    /// Release observations on scene teardown.
    func stopObserving() {
        facadeObservation?.cancel()
        facadeObservation = nil
        editorObservation?.cancel()
        editorObservation = nil
        workspaceObservation?.cancel()
        workspaceObservation = nil
        observedEditorID = nil
        isObserving = false
        workspaceSearch.cancel()
    }

    private func apply(sceneSnapshot snapshot: IOSAppSceneSnapshot) {
        let previousIdentity = sceneSnapshot.document?.revision.documentID
        sceneSnapshot = snapshot
        if !IOSShellWorkspaceProjection.matches(workspaceSnapshot, snapshot.workspace) {
            workspaceSnapshot = snapshot.workspace
            if presentation == .workspaceSearch {
                workspaceSearch.scheduleSearch(environment: workspaceSearchEnvironment())
            }
        }
        let identity = snapshot.document?.revision.documentID
        if previousIdentity != identity {
            if !(isActivatingWorkspaceSearch && presentation == .workspaceSearch) { dismissPresentation() }
            if identity == nil { navigationPath = [] }
        }
        observeEditorIfNeeded()
        republishChrome()
    }

    private func observeEditorIfNeeded() {
        guard let editor = facade.capabilities.editor else {
            editorObservation?.cancel()
            editorObservation = nil
            observedEditorID = nil
            editorSnapshot = nil
            return
        }
        let identifier = ObjectIdentifier(editor)
        guard observedEditorID != identifier else { return }
        editorObservation?.cancel()
        observedEditorID = identifier
        editorSnapshot = editor.captureSnapshot()
        editorObservation = editor.observe { [weak self] event in
            guard let self else { return }
            switch event {
            case let .snapshotChanged(snapshot):
                let prev = editorSnapshot?.revision.version
                editorSnapshot = snapshot
                if presentation == .workspaceSearch, workspaceSearch.hasQuery, snapshot.revision.version != prev {
                    workspaceSearch.scheduleSearch(environment: workspaceSearchEnvironment(), reusingReads: true)
                }
            case let .detached(_, bindingID):
                if editorSnapshot?.bindingID == bindingID { editorSnapshot = nil }
            }
            republishChrome()
        }
    }

    /// Content notices drop that path's cached text. Root metadata refreshes with the
    /// same tree reuse reads and join the debounce instead of rereading the folder.
    private func handle(workspaceEvent event: IOSWorkspaceEvent) {
        switch event {
        case let .resourceChanged(location):
            guard let current = workspaceSnapshot, location.workspaceID == current.workspaceID,
                  location.accessGeneration == current.accessGeneration else { return }
            workspaceSearch.invalidateCachedRead(location)
            researchOpenFolder()
        case let .snapshotChanged(snapshot):
            guard let current = workspaceSnapshot, snapshot.workspaceID == current.workspaceID,
                  snapshot.accessGeneration == current.accessGeneration, snapshot.requestID != current.requestID,
                  IOSShellWorkspaceProjection.matches(current, snapshot) else { return }
            researchOpenFolder()
        case .invalidated, .unavailable:
            break
        }
    }

    private func researchOpenFolder() {
        guard presentation == .workspaceSearch, workspaceSearch.hasQuery else { return }
        workspaceSearch.scheduleSearch(environment: workspaceSearchEnvironment(), reusingReads: true)
    }

    private func republishChrome() {
        let next = IOSShellChromeSnapshot(scene: sceneSnapshot, editor: editorSnapshot)
        if next != chrome { chrome = next }
    }

    /// Recomputes the content layout from the actual document-area width and
    /// size class. The preview is attached only while the result shows it.
    func updateLayout(prefersRegularWidth: Bool, contentWidth: CGFloat) {
        setLayout(IOSContentLayoutPolicy.layout(
            prefersRegularWidth: prefersRegularWidth, contentWidth: contentWidth, preferredPane: preferredPane
        ))
    }

    /// The preferred single pane changed (segmented control / toggle button).
    /// In side-by-side mode this is a no-op for layout; in toggle mode it
    /// shows the other pane and reuses the same native views.
    func showPane(_ pane: IOSEditorPane) {
        preferredPane = pane
        if case .single = layout { setLayout(.single(pane)) }
    }

    private func setLayout(_ next: IOSContentLayout) {
        guard next != layout else { return }
        layout = next
        onLayoutChange?(next)
    }

    var currentEditor: (any IOSSourceEditorControlling)? {
        facade.capabilities.editor
    }

    /// The next document is still opening: the chrome shows its state, but the native views
    /// keep the text of the previous document until the new one is attached.
    private var hostedViewsAreStale: Bool {
        chrome.hasDocument && chrome.documentIdentity == nil
    }

    var editorHostView: UIView? {
        guard !hostedViewsAreStale else { return nil }
        return hostedViews.editorView(for: facade.capabilities.editor, make: surfaces.makeEditorView)
    }

    var previewHostView: UIView? {
        guard layout.showsPreview, !hostedViewsAreStale else { return nil }
        return hostedViews.previewView(for: facade.capabilities.preview, make: surfaces.makePreviewView)
    }

    /// Re-validate command ownership against the facade at dispatch time.
    /// Returns false when the expected binding is no longer the installed one —
    /// a stale editor can never receive commands through this path.
    @discardableResult
    func claimCommandFocus() -> Bool {
        guard let snapshot = editorSnapshot else { return false }
        return facade.setCommandFocus(true, expected: snapshot.revision.documentID, bindingID: snapshot.bindingID)
    }

    func releaseCommandFocus() {
        guard let snapshot = editorSnapshot else { return }
        _ = facade.setCommandFocus(false, expected: snapshot.revision.documentID, bindingID: snapshot.bindingID)
    }

    func documentScreenDidAppear() {
        documentScreenMountCount += 1
        claimCommandFocus()
    }

    func documentScreenDidDisappear() {
        documentScreenMountCount = max(0, documentScreenMountCount - 1)
        if documentScreenMountCount == 0 { releaseCommandFocus() }
    }

    /// The current sheet's context (for hosted content factories).
    /// Image-pick presentation captures the open Markdown document and the
    /// current grant up front — the flow must not retarget after the user
    /// moves the caret or changes selection mid-pick (09's contract).
    /// The writer derives the asset directory from this document's parent.
    func present(_ sheet: IOSShellPresentation) {
        guard presentation != sheet else { return }
        dismissPresentation()
        sheetContext = IOSShellSheetContext(
            facade: facade, editor: currentEditor, presentation: sheet,
            destination: sheet == .imagePicker ? sceneSnapshot.document?.location : nil,
            grant: sheet == .imagePicker ? surfaces.currentGrant?() : nil
        )
        presentation = sheet
    }

    /// User cancel, sheet swipe-down or a document switch all funnel here.
    /// Dismissal notifies hosted content exactly once and never commits a
    /// pending proposal on its behalf.
    func dismissPresentation() {
        guard presentation != nil else { return }
        presentation = nil
        let context = sheetContext
        sheetContext = nil
        context?.notifyDismissed()
    }

    var sceneWorkspaceEntries: [IOSWorkspaceEntry] {
        workspaceSnapshot?.entries ?? []
    }
}

extension IOSShellSceneState {
    /// Open a file entry from the workspace browser.
    @discardableResult
    func openEntry(_ entry: IOSWorkspaceEntry) -> Task<Void, Never>? {
        guard case .document = entry.kind, case .available = entry.availability else { return nil }
        selectedEntryID = entry.id
        return perform {
            try await self.facade.openSelectedURL(entry.location.fileURL, scope: .singleFile)
            guard let opened = self.facade.snapshot.document,
                  self.sameWorkspacePath(opened.location, entry.location) else { return }
            self.navigateToDocument()
        }
    }

    /// Compact stacks push `.document` when the user taps a file row (even the
    /// already-open one). A no-op in regular width, where the document is the
    /// always-visible detail column.
    func navigateToDocument() {
        if !navigationPath.contains(.document) { navigationPath.append(.document) }
    }

    /// Selects an available folder row so New File creates inside it (`newFileTarget`).
    /// Rows were only tappable for documents, so a folder could never be the target.
    @discardableResult
    func selectDirectory(_ entry: IOSWorkspaceEntry) -> Bool {
        guard case .directory = entry.kind, case .available = entry.availability else { return false }
        selectedEntryID = entry.id
        return true
    }

    /// New File only uses the current directory grant. A file URL or an
    /// existing row cannot authorize its parent, including an empty workspace.
    var newFileTarget: IOSFileLocation? {
        guard let workspace = workspaceSnapshot, let grant = surfaces.currentGrant?(), grant.scope == .directory,
              grant.workspaceID == workspace.workspaceID, grant.accessGeneration == workspace.accessGeneration
        else { return nil }
        if let selected = selectedEntryID.flatMap({ id in sceneWorkspaceEntries.depthFirstFirst { $0.id == id } }),
           selected.location.workspaceID == grant.workspaceID,
           selected.location.accessGeneration == grant.accessGeneration,
           WorkspaceRelativePath(spelling: selected.location.relativePath) != nil,
           case .available(canWrite: true) = selected.availability
        {
            if case .directory = selected.kind { return selected.location }
            if let parent = selected.location.parentDirectoryLocation { return parent }
        }
        return IOSFileLocation(
            workspaceID: grant.workspaceID, accessGeneration: grant.accessGeneration,
            relativePath: "", fileURL: grant.rootURL, resourceID: nil
        )
    }

    func createDocument() {
        if let target = newFileTarget { perform { try await self.facade.createDocument(at: target) } }
    }

    @discardableResult
    func saveCurrentDocument() -> Task<Void, Never> {
        perform { _ = try await self.facade.saveCurrentDocument() }
    }

    @discardableResult
    func resolveExternal(_ choice: IOSExternalResolution) -> Task<Void, Never> {
        perform { try await self.facade.resolveExternal(choice) }
    }

    /// Explicit reselection preserves the current native source until the same
    /// scene's safe-close path permits a new grant. No same-location no-op.
    func reselectUnavailableDocument() {
        if chrome.status == .unavailable { surfaces.reselectUnavailableWorkspace?() }
    }

    func dismissError() {
        presentedError = nil
    }

    @discardableResult
    func flushForBackground(assertion: IOSBackgroundFlushAssertion = .init()) -> Task<Void, Never> {
        assertion.begin()
        return Task { @MainActor in
            defer { assertion.end() }
            _ = await facade.flushForBackground()
        }
    }

    @discardableResult
    private func perform(_ operation: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            do {
                try await operation()
            } catch is CancellationError {} catch {
                presentedError = IOSShellError(
                    title: "Couldn't Complete", message: IOSOperationFeedback.message(for: error)
                )
            }
        }
    }

    func sameWorkspacePath(_ lhs: IOSFileLocation, _ rhs: IOSFileLocation) -> Bool {
        lhs.workspaceID == rhs.workspaceID && lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
    }
}

/// One assertion per move to the background. An old expiration can only end its own flush.
@MainActor
final class IOSBackgroundFlushAssertion {
    typealias Begin = @MainActor @Sendable (@escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    private var id: UIBackgroundTaskIdentifier = .invalid
    private let acquire: Begin
    private let release: @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void

    nonisolated init(
        acquire: @escaping Begin = {
            UIApplication.shared.beginBackgroundTask(
                withName: "Save document and recovery draft", expirationHandler: $0
            )
        },
        release: @escaping @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void = {
            UIApplication.shared.endBackgroundTask($0)
        }
    ) {
        self.acquire = acquire
        self.release = release
    }

    func begin() {
        id = acquire { [weak self] in self?.end() }
    }

    func end() {
        guard id != .invalid else { return }
        let finished = id
        id = .invalid
        release(finished)
    }
}
