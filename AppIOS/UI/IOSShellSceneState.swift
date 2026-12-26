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
    private var lastContentWidth: CGFloat = 0
    private var lastPrefersRegularWidth = false
    private var isObserving = false
    private var isActivatingWorkspaceSearch = false
    private var documentScreenMountCount = 0
    private var backgroundFlushTask: Task<Void, Never>?

    init(
        facade: any IOSAppSceneControlling,
        surfaces: IOSShellFeatureSurfaces = IOSShellFeatureSurfaces()
    ) {
        self.facade = facade
        self.surfaces = surfaces
        sceneSnapshot = facade.snapshot
        workspaceSnapshot = facade.snapshot.workspace
        chrome = IOSShellChromeSnapshot(scene: facade.snapshot, editor: nil)
        layout = .single(.source)
    }

    // MARK: Observation

    /// Called by the root view's onAppear. Idempotent.
    func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        editorSnapshot = facade.capabilities.editor?.captureSnapshot()
        facadeObservation = facade.observe { [weak self] snapshot in
            self?.apply(sceneSnapshot: snapshot)
        }
        observeWorkspaceIfNeeded()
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
            // A pending sheet proposal is bound to the old document's capture;
            // leaving it up would only produce refusals against the new one.
            // Keep workspace search up while its cross-file reveal is in flight
            // so a reveal failure is reported in-place rather than silently dropped.
            if !(isActivatingWorkspaceSearch && presentation == .workspaceSearch) {
                dismissPresentation()
            }
            if identity == nil {
                navigationPath = []
            }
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
            self?.handle(editorEvent: event)
        }
    }

    private func handle(editorEvent event: IOSSourceEditorEvent) {
        switch event {
        case let .snapshotChanged(snapshot):
            let previousVersion = editorSnapshot?.revision.version
            editorSnapshot = snapshot
            if presentation == .workspaceSearch,
               workspaceSearch.hasQuery,
               snapshot.revision.version != previousVersion
            {
                // Only the open buffer changed: other files keep their earlier reads.
                workspaceSearch.scheduleSearch(environment: workspaceSearchEnvironment(), reusingReads: true)
            }
        case let .detached(_, bindingID):
            if editorSnapshot?.bindingID == bindingID {
                editorSnapshot = nil
            }
        }
        republishChrome()
    }

    private func observeWorkspaceIfNeeded() {
        workspaceObservation?.cancel()
        workspaceObservation = facade.capabilities.workspace?.observe { [weak self] event in
            self?.handle(workspaceEvent: event)
        }
    }

    /// Content notices drop that path's cached text. Root metadata refreshes with the
    /// same tree reuse reads and join the debounce instead of rereading the folder.
    private func handle(workspaceEvent event: IOSWorkspaceEvent) {
        switch event {
        case let .resourceChanged(location):
            guard let current = workspaceSnapshot,
                  location.workspaceID == current.workspaceID,
                  location.accessGeneration == current.accessGeneration
            else { return }
            workspaceSearch.invalidateCachedRead(location)
            researchOpenFolder()
        case let .snapshotChanged(snapshot):
            guard let current = workspaceSnapshot,
                  snapshot.workspaceID == current.workspaceID,
                  snapshot.accessGeneration == current.accessGeneration,
                  snapshot.requestID != current.requestID,
                  IOSShellWorkspaceProjection.matches(current, snapshot)
            else { return }
            researchOpenFolder()
        case .invalidated, .unavailable:
            break
        }
    }

    private func researchOpenFolder() {
        guard presentation == .workspaceSearch, workspaceSearch.hasQuery else { return }
        workspaceSearch.scheduleSearch(
            environment: workspaceSearchEnvironment(),
            reusingReads: true
        )
    }

    private func republishChrome() {
        let next = IOSShellChromeSnapshot(scene: sceneSnapshot, editor: editorSnapshot)
        if next != chrome {
            chrome = next
        }
    }

    // MARK: Layout

    /// Recomputes the content layout from the actual document-area width and
    /// size class. Both panes stay mounted regardless of the result.
    func updateLayout(prefersRegularWidth: Bool, contentWidth: CGFloat) {
        lastPrefersRegularWidth = prefersRegularWidth
        lastContentWidth = contentWidth
        let next = IOSContentLayoutPolicy.layout(
            prefersRegularWidth: prefersRegularWidth,
            contentWidth: contentWidth,
            preferredPane: preferredPane
        )
        setLayout(next)
    }

    /// The preferred single pane changed (segmented control / toggle button).
    /// In side-by-side mode this is a no-op for layout; in toggle mode the
    /// visibility flips without touching the native views.
    func showPane(_ pane: IOSEditorPane) {
        preferredPane = pane
        if case .single = layout {
            setLayout(.single(pane))
        }
    }

    private func setLayout(_ next: IOSContentLayout) {
        guard next != layout else { return }
        layout = next
        onLayoutChange?(next)
    }

    // MARK: Hosted views

    var currentEditor: (any IOSSourceEditorControlling)? {
        facade.capabilities.editor
    }

    var editorHostView: UIView? {
        hostedViews.editorView(for: facade.capabilities.editor, make: surfaces.makeEditorView)
    }

    var previewHostView: UIView? {
        hostedViews.previewView(for: facade.capabilities.preview, make: surfaces.makePreviewView)
    }

    // MARK: Command focus

    /// Re-validate command ownership against the facade at dispatch time.
    /// Returns false when the expected binding is no longer the installed one —
    /// a stale editor can never receive commands through this path.
    @discardableResult
    func claimCommandFocus() -> Bool {
        guard let snapshot = editorSnapshot else { return false }
        return facade.setCommandFocus(
            true,
            expected: snapshot.revision.documentID,
            bindingID: snapshot.bindingID
        )
    }

    func releaseCommandFocus() {
        guard let snapshot = editorSnapshot else { return }
        _ = facade.setCommandFocus(
            false,
            expected: snapshot.revision.documentID,
            bindingID: snapshot.bindingID
        )
    }

    func documentScreenDidAppear() {
        documentScreenMountCount += 1
        claimCommandFocus()
    }

    func documentScreenDidDisappear() {
        documentScreenMountCount = max(0, documentScreenMountCount - 1)
        if documentScreenMountCount == 0 {
            releaseCommandFocus()
        }
    }

    // MARK: Sheets

    /// The current sheet's context (for hosted content factories).
    /// Image-pick presentation captures the open Markdown document and the
    /// current grant up front — the flow must not retarget after the user
    /// moves the caret or changes selection mid-pick (09's contract).
    /// The writer derives the asset directory from this document's parent.
    func present(_ sheet: IOSShellPresentation) {
        guard presentation != sheet else { return }
        dismissPresentation()
        let context = IOSShellSheetContext(
            facade: facade,
            editor: currentEditor,
            presentation: sheet,
            destination: sheet == .imagePicker ? sceneSnapshot.document?.location : nil,
            grant: sheet == .imagePicker ? surfaces.currentGrant?() : nil
        )
        sheetContext = context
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

    var isPresentingSheet: Bool {
        presentation != nil
    }

    // MARK: Facade-delegated operations

    var sceneWorkspaceEntries: [IOSWorkspaceEntry] {
        workspaceSnapshot?.entries ?? []
    }

    /// Open a file entry from the workspace browser.
    @discardableResult
    func openEntry(_ entry: IOSWorkspaceEntry) -> Task<Void, Never>? {
        guard case .document = entry.kind,
              case .available = entry.availability
        else {
            return nil
        }
        selectedEntryID = entry.id
        return perform {
            try await self.facade.openSelectedURL(entry.location.fileURL, scope: .singleFile)
            guard let opened = self.facade.snapshot.document,
                  self.sameWorkspacePath(opened.location, entry.location)
            else { return }
            self.navigateToDocument()
        }
    }

    /// Compact stacks push `.document` when the user taps a file row (even the
    /// already-open one). A no-op in regular width, where the document is the
    /// always-visible detail column.
    func navigateToDocument() {
        guard !navigationPath.contains(.document) else { return }
        navigationPath.append(.document)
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
        guard let workspace = workspaceSnapshot,
              let grant = surfaces.currentGrant?(), grant.scope == .directory,
              grant.workspaceID == workspace.workspaceID,
              grant.accessGeneration == workspace.accessGeneration
        else { return nil }
        if let selected = selectedEntryID.flatMap({ id in sceneWorkspaceEntries.depthFirstFirst { $0.id == id } }),
           selected.location.workspaceID == grant.workspaceID,
           selected.location.accessGeneration == grant.accessGeneration,
           WorkspaceRelativePath(spelling: selected.location.relativePath) != nil,
           case .available(canWrite: true) = selected.availability
        {
            if case .directory = selected.kind {
                return selected.location
            }
            if let parent = selected.location.parentDirectoryLocation {
                return parent
            }
        }
        return IOSFileLocation(
            workspaceID: grant.workspaceID, accessGeneration: grant.accessGeneration,
            relativePath: "", fileURL: grant.rootURL, resourceID: nil
        )
    }

    func createDocument() {
        guard let target = newFileTarget else { return }
        perform {
            try await self.facade.createDocument(at: target)
        }
    }

    @discardableResult
    func saveCurrentDocument() -> Task<Void, Never> {
        perform {
            _ = try await self.facade.saveCurrentDocument()
        }
    }

    @discardableResult
    func resolveExternal(_ choice: IOSExternalResolution) -> Task<Void, Never> {
        perform {
            try await self.facade.resolveExternal(choice)
        }
    }

    /// Explicit reselection preserves the current native source until the same
    /// scene's safe-close path permits a new grant. No same-location no-op.
    func reselectUnavailableDocument() {
        guard chrome.status == .unavailable else { return }
        surfaces.reselectUnavailableWorkspace?()
    }

    @discardableResult
    func flushForBackground(assertion: IOSBackgroundFlushAssertion = .init()) -> Task<Void, Never> {
        if let existing = backgroundFlushTask {
            return existing
        }
        var expired = false
        var taskBox: Task<Void, Never>?
        assertion.begin {
            expired = true
            taskBox?.cancel()
        }
        let task = Task { @MainActor [weak self] in
            defer {
                self?.backgroundFlushTask = nil
                assertion.end()
            }
            guard let self else { return }
            _ = await facade.flushForBackground()
        }
        taskBox = task
        backgroundFlushTask = task
        if expired {
            task.cancel()
        }
        return task
    }

    @discardableResult
    private func perform(_ operation: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            do {
                try await operation()
            } catch is CancellationError {
                return
            } catch {
                presentedError = IOSShellError(
                    title: "Couldn't Complete",
                    message: IOSOperationFeedback.message(for: error)
                )
            }
        }
    }

    func dismissError() {
        presentedError = nil
    }
}

extension IOSShellSceneState {
    var canSearchWorkspace: Bool {
        guard chrome.hasWorkspace else { return false }
        guard let currentGrant = surfaces.currentGrant else { return true }
        guard let grant = currentGrant(), let tree = workspaceSnapshot,
              grant.workspaceID == tree.workspaceID,
              grant.accessGeneration == tree.accessGeneration
        else { return false }
        return grant.scope == .directory
    }

    func presentWorkspaceSearch() {
        guard canSearchWorkspace else { return }
        present(.workspaceSearch)
    }

    func refreshWorkspaceSearch() {
        workspaceSearch.scheduleSearch(environment: workspaceSearchEnvironment(), immediate: true)
    }

    func updateWorkspaceSearchQuery(_ query: String) {
        workspaceSearch.scheduleSearch(query: query, environment: workspaceSearchEnvironment())
    }

    func updateWorkspaceSearchCase(_ value: TextSearchCaseSensitivity) {
        workspaceSearch.scheduleSearch(
            caseSensitivity: value,
            environment: workspaceSearchEnvironment(),
            immediate: true
        )
    }

    func updateWorkspaceSearchWholeWord(_ value: Bool) {
        workspaceSearch.scheduleSearch(
            wholeWord: value,
            environment: workspaceSearchEnvironment(),
            immediate: true
        )
    }

    func openWorkspaceSearchHit(_ hit: IOSWorkspaceSearchHit, in section: IOSWorkspaceSearchSection) {
        // One activation at a time: a repeated tap does not open the file twice.
        guard workspaceSearchActivation == nil else { return }
        let location = section.location
        workspaceSearchActivation = Task { @MainActor in
            defer { self.workspaceSearchActivation = nil }
            await self.activateWorkspaceSearch(hit, location: location)
        }
    }

    private func activateWorkspaceSearch(_ hit: IOSWorkspaceSearchHit, location: IOSFileLocation) async {
        isActivatingWorkspaceSearch = true
        defer { isActivatingWorkspaceSearch = false }
        let alreadyOpen = sceneSnapshot.document.map { sameWorkspacePath($0.location, location) } ?? false
        if !alreadyOpen {
            do {
                try await facade.openSelectedURL(location.fileURL, scope: .singleFile)
            } catch is CancellationError {
                return
            } catch {
                presentedError = IOSShellError(
                    title: "Couldn't Open Match",
                    message: IOSOperationFeedback.message(for: error)
                )
                return
            }
        }
        guard let stored = sceneSnapshot.document, sameWorkspacePath(stored.location, location),
              let editor = currentEditor, let snapshot = editor.captureSnapshot(),
              snapshot.revision.documentID == stored.revision.documentID
        else {
            workspaceSearch.report("The match could not be selected.")
            return
        }
        let source = snapshot.document.text as NSString
        guard NSMaxRange(hit.range) <= source.length, source.substring(with: hit.range) == hit.matchedText else {
            workspaceSearch.report("The file changed before the match could be selected.")
            return
        }
        guard editor.reveal(hit.range, expected: snapshot.revision) else {
            workspaceSearch.report("The match could not be selected.")
            return
        }
        dismissPresentation()
        navigateToDocument()
    }

    func workspaceSearchEnvironment() -> IOSWorkspaceSearchEnvironment {
        let grant = surfaces.currentGrant?()
        let tree = workspaceSnapshot
        let scope: IOSWorkspaceScope? = {
            guard let grant, let tree,
                  grant.workspaceID == tree.workspaceID,
                  grant.accessGeneration == tree.accessGeneration
            else { return nil }
            return grant.scope
        }()
        let open: IOSWorkspaceSearchOpenDocument? = {
            guard let stored = sceneSnapshot.document, let tree,
                  stored.location.workspaceID == tree.workspaceID
            else { return nil }
            let text: String = if let editor = editorSnapshot,
                                  editor.revision.documentID == stored.revision.documentID
            {
                editor.document.text
            } else {
                stored.document.text
            }
            return IOSWorkspaceSearchOpenDocument(
                workspaceID: stored.location.workspaceID,
                relativePath: stored.location.relativePath,
                text: text
            )
        }()
        return IOSWorkspaceSearchEnvironment(
            scope: scope,
            entries: tree?.entries ?? [],
            openDocument: open,
            read: surfaces.readWorkspaceDocument ?? { _ in throw IOSWorkspaceFailure.unavailable },
            beginSession: surfaces.beginWorkspaceSearchSession
        )
    }

    private func sameWorkspacePath(_ lhs: IOSFileLocation, _ rhs: IOSFileLocation) -> Bool {
        lhs.workspaceID == rhs.workspaceID && lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
    }
}

/// One assertion per background transition. An old expiration can only end its own flush.
@MainActor
final class IOSBackgroundFlushAssertion {
    private var id: UIBackgroundTaskIdentifier = .invalid

    typealias Begin = @MainActor @Sendable (@escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    private let acquire: Begin
    private let release: @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void

    nonisolated init(
        acquire: @escaping Begin = {
            UIApplication.shared.beginBackgroundTask(
                withName: "Save document and recovery draft",
                expirationHandler: $0
            )
        },
        release: @escaping @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void = {
            UIApplication.shared.endBackgroundTask($0)
        }
    ) {
        self.acquire = acquire
        self.release = release
    }

    func begin(onExpire: (@MainActor () -> Void)? = nil) {
        id = acquire { [weak self] in
            onExpire?()
            self?.end()
        }
    }

    func end() {
        guard id != .invalid else { return }
        let finished = id
        id = .invalid
        release(finished)
    }
}
