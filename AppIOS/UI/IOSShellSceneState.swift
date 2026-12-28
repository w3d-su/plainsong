import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKitContracts
import SwiftUI
import UIKit
import WorkspaceCore
import WorkspaceKitIOS

@MainActor
final class IOSShellSceneState: ObservableObject {
    let facade: any IOSAppSceneControlling
    var surfaces: IOSShellFeatureSurfaces

    @Published private(set) var chrome: IOSShellChromeSnapshot
    @Published private(set) var workspaceSnapshot: IOSWorkspaceSnapshot?
    @Published private(set) var layout: IOSContentLayout
    var onLayoutChange: ((IOSContentLayout) -> Void)?
    @Published var preferredPane: IOSEditorPane = .source
    @Published private(set) var presentation: IOSShellPresentation?
    @Published var navigationPath: [IOSShellRoute] = []
    @Published var selectedEntryID: IOSWorkspaceEntry.ID?
    @Published var presentedError: IOSShellError?
    @Published var exportStatus: String?
    let workspaceSearch = IOSWorkspaceSearchController()
    var workspaceSearchActivation: Task<Void, Never>?
    var isActivatingWorkspaceSearch = false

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
    private var backgroundFlushTask: Task<Void, Never>?

    init(facade: any IOSAppSceneControlling, surfaces: IOSShellFeatureSurfaces = IOSShellFeatureSurfaces()) {
        self.facade = facade
        self.surfaces = surfaces
        sceneSnapshot = facade.snapshot
        workspaceSnapshot = facade.snapshot.workspace
        chrome = IOSShellChromeSnapshot(scene: facade.snapshot, editor: nil)
        layout = .single(.source)
    }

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

    func updateLayout(prefersRegularWidth: Bool, contentWidth: CGFloat) {
        setLayout(IOSContentLayoutPolicy.layout(
            prefersRegularWidth: prefersRegularWidth, contentWidth: contentWidth, preferredPane: preferredPane
        ))
    }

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

    var editorHostView: UIView? {
        hostedViews.editorView(for: facade.capabilities.editor, make: surfaces.makeEditorView)
    }

    var previewHostView: UIView? {
        guard layout.showsPreview else { return nil }
        return hostedViews.previewView(for: facade.capabilities.preview, make: surfaces.makePreviewView)
    }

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

    var sceneWorkspaceEntries: [IOSWorkspaceEntry] {
        workspaceSnapshot?.entries ?? []
    }
}

extension IOSShellSceneState {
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

    func navigateToDocument() {
        if !navigationPath.contains(.document) { navigationPath.append(.document) }
    }

    @discardableResult
    func selectDirectory(_ entry: IOSWorkspaceEntry) -> Bool {
        guard case .directory = entry.kind, case .available = entry.availability else { return false }
        selectedEntryID = entry.id
        return true
    }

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

    func reselectUnavailableDocument() {
        if chrome.status == .unavailable { surfaces.reselectUnavailableWorkspace?() }
    }

    func dismissError() {
        presentedError = nil
    }

    @discardableResult
    func flushForBackground(assertion: IOSBackgroundFlushAssertion = .init()) -> Task<Void, Never> {
        if let existing = backgroundFlushTask { return existing }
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
        if expired { task.cancel() }
        return task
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
