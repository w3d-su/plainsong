import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKitContracts
import SwiftUI
import UIKit
import WorkspaceCore
import WorkspaceKitIOS

@MainActor final class IOSShellSceneState: ObservableObject {
    let facade: any IOSAppSceneControlling
    var surfaces: IOSShellFeatureSurfaces, onLayoutChange: ((IOSContentLayout) -> Void)?
    @Published private(set) var chrome: IOSShellChromeSnapshot
    @Published private(set) var workspaceSnapshot: IOSWorkspaceSnapshot?
    @Published private(set) var layout: IOSContentLayout = .single(.source)
    @Published var preferredPane: IOSEditorPane = .source
    @Published private(set) var presentation: IOSShellPresentation?
    @Published var navigationPath: [IOSShellRoute] = []
    @Published var selectedEntryID: IOSWorkspaceEntry.ID?
    @Published var presentedError: IOSShellError?
    @Published var exportStatus: String?
    let workspaceSearch = IOSWorkspaceSearchController()
    var workspaceSearchActivation: Task<Void, Never>?, isActivatingWorkspaceSearch = false
    private(set) var editorSnapshot: IOSSourceEditorSnapshot?, sceneSnapshot: IOSAppSceneSnapshot
    private(set) var sheetContext: IOSShellSheetContext?
    lazy var actionRouter = IOSShellActionRouter(scene: self)

    private var facadeObs: (any IOSObservation)?, editorObs: (any IOSObservation)?, workspaceObs: (any IOSObservation)?
    private var observedEditorID: ObjectIdentifier?, isObserving = false, mountCount = 0
    private var backgroundFlushTask: Task<Void, Never>?
    private var edHostID: ObjectIdentifier?, edHostView: UIView?, prHostID: ObjectIdentifier?, prHostView: UIView?

    init(facade: any IOSAppSceneControlling, surfaces: IOSShellFeatureSurfaces = IOSShellFeatureSurfaces()) {
        self.facade = facade; self.surfaces = surfaces; sceneSnapshot = facade.snapshot
        workspaceSnapshot = facade.snapshot.workspace; chrome = .init(scene: facade.snapshot, editor: nil)
    }

    func showError(_ title: String, _ message: String) {
        presentedError = .init(title: title, message: message)
    }

    func startObserving() {
        guard !isObserving else { return }
        isObserving = true; editorSnapshot = facade.capabilities.editor?.captureSnapshot()
        facadeObs = facade.observe { [weak self] snap in
            guard let self else { return }
            let prevID = sceneSnapshot.document?.revision.documentID; sceneSnapshot = snap
            if !IOSShellWorkspaceProjection.matches(workspaceSnapshot, snap.workspace) {
                workspaceSnapshot = snap.workspace
                if presentation == .workspaceSearch {
                    workspaceSearch.scheduleSearch(environment: workspaceSearchEnvironment())
                }
            }
            let id = snap.document?.revision.documentID
            if prevID != id {
                if !(isActivatingWorkspaceSearch && presentation == .workspaceSearch) { dismissPresentation() }
                if id == nil { navigationPath = [] }
            }
            observeEditorIfNeeded(); republishChrome()
        }
        workspaceObs?.cancel()
        workspaceObs = facade.capabilities.workspace?.observe { [weak self] in self?.handle(workspaceEvent: $0) }
        observeEditorIfNeeded(); republishChrome()
    }

    func stopObserving() {
        facadeObs?.cancel(); facadeObs = nil; editorObs?.cancel(); editorObs = nil; workspaceObs?.cancel()
        workspaceObs = nil; observedEditorID = nil; isObserving = false; workspaceSearch.cancel()
    }

    private func observeEditorIfNeeded() {
        guard let ed = facade.capabilities.editor else {
            editorObs?.cancel(); editorObs = nil; observedEditorID = nil; editorSnapshot = nil; return
        }
        let id = ObjectIdentifier(ed); guard observedEditorID != id else { return }
        editorObs?.cancel(); observedEditorID = id; editorSnapshot = ed.captureSnapshot()
        editorObs = ed.observe { [weak self] ev in
            guard let self else { return }
            switch ev {
            case let .snapshotChanged(sn):
                let prev = editorSnapshot?.revision.version; editorSnapshot = sn
                if presentation == .workspaceSearch, !workspaceSearch.queryText.isEmpty, sn.revision.version != prev {
                    workspaceSearch.scheduleSearch(environment: workspaceSearchEnvironment(), reusingReads: true)
                }
            case let .detached(_, bid): if editorSnapshot?.bindingID == bid { editorSnapshot = nil }
            }
            republishChrome()
        }
    }

    private func handle(workspaceEvent ev: IOSWorkspaceEvent) {
        guard let cur = workspaceSnapshot else { return }
        switch ev {
        case let .resourceChanged(loc):
            guard loc.workspaceID == cur.workspaceID, loc.accessGeneration == cur.accessGeneration else { return }
            workspaceSearch.invalidateCachedRead(loc)
        case let .snapshotChanged(sn):
            guard sn.workspaceID == cur.workspaceID, sn.accessGeneration == cur.accessGeneration,
                  sn.requestID != cur.requestID, IOSShellWorkspaceProjection.matches(cur, sn) else { return }
        case .invalidated, .unavailable: return
        }
        if presentation == .workspaceSearch, !workspaceSearch.queryText.isEmpty {
            workspaceSearch.scheduleSearch(environment: workspaceSearchEnvironment(), reusingReads: true)
        }
    }

    private func republishChrome() {
        let next = IOSShellChromeSnapshot(scene: sceneSnapshot, editor: editorSnapshot)
        if next != chrome { chrome = next }
    }

    func updateLayout(prefersRegularWidth: Bool, contentWidth: CGFloat) {
        let next: IOSContentLayout = prefersRegularWidth && contentWidth >= 900 ? .sideBySide : .single(preferredPane)
        if next != layout { layout = next; onLayoutChange?(next) }
    }

    func showPane(_ pane: IOSEditorPane) {
        preferredPane = pane
        if case .single = layout, layout != .single(pane) { layout = .single(pane); onLayoutChange?(.single(pane)) }
    }

    var sceneWorkspaceEntries: [IOSWorkspaceEntry] {
        workspaceSnapshot?.entries ?? []
    }

    var editorHostView: UIView? {
        resolveHost(facade.capabilities.editor.map(ObjectIdentifier.init), &edHostID, &edHostView) {
            facade.capabilities.editor.flatMap { surfaces.makeEditorView?($0) }
        }
    }

    var previewHostView: UIView? {
        guard layout.showsPreview else { return nil }
        return resolveHost(facade.capabilities.preview.map(ObjectIdentifier.init), &prHostID, &prHostView) {
            facade.capabilities.preview.flatMap { surfaces.makePreviewView?($0) }
        }
    }

    private func resolveHost(_ id: ObjectIdentifier?, _ slotID: inout ObjectIdentifier?,
                             _ slotView: inout UIView?, _ make: () -> UIView?) -> UIView?
    {
        guard let id else { slotID = nil; slotView = nil; return nil }
        if slotID == id, let slotView { return slotView }
        let vw = make(); slotView = vw; slotID = vw == nil ? nil : id; return vw
    }

    @discardableResult func claimCommandFocus() -> Bool {
        editorSnapshot.map {
            facade.setCommandFocus(true, expected: $0.revision.documentID, bindingID: $0.bindingID)
        } ?? false
    }

    func releaseCommandFocus() {
        if let sn = editorSnapshot {
            _ = facade.setCommandFocus(false, expected: sn.revision.documentID, bindingID: sn.bindingID)
        }
    }

    func documentScreenDidAppear() {
        mountCount += 1; claimCommandFocus()
    }

    func documentScreenDidDisappear() {
        mountCount = max(0, mountCount - 1); if mountCount == 0 { releaseCommandFocus() }
    }

    func present(_ sheet: IOSShellPresentation) {
        guard presentation != sheet else { return }; dismissPresentation()
        sheetContext = .init(facade: facade, editor: facade.capabilities.editor, presentation: sheet,
                             destination: sheet == .imagePicker ? sceneSnapshot.document?.location : nil,
                             grant: sheet == .imagePicker ? surfaces.currentGrant?() : nil)
        presentation = sheet
    }

    func dismissPresentation() {
        guard presentation != nil else { return }
        presentation = nil; let ctx = sheetContext; sheetContext = nil; ctx?.notifyDismissed()
    }

    @discardableResult func openEntry(_ entry: IOSWorkspaceEntry) -> Task<Void, Never>? {
        guard case .document = entry.kind, case .available = entry.availability else { return nil }
        selectedEntryID = entry.id
        return perform {
            try await self.facade.openSelectedURL(entry.location.fileURL, scope: .singleFile)
            guard let op = self.facade.snapshot.document, op.location.workspaceID == entry.location.workspaceID,
                  op.location.relativePath.utf8.elementsEqual(entry.location.relativePath.utf8) else { return }
            self.navigateToDocument()
        }
    }

    func navigateToDocument() {
        if !navigationPath.contains(.document) { navigationPath.append(.document) }
    }

    @discardableResult func selectDirectory(_ entry: IOSWorkspaceEntry) -> Bool {
        guard case .directory = entry.kind, case .available = entry.availability else { return false }
        selectedEntryID = entry.id; return true
    }

    var newFileTarget: IOSFileLocation? {
        guard let ws = workspaceSnapshot, let gr = surfaces.currentGrant?(), gr.scope == .directory,
              gr.workspaceID == ws.workspaceID, gr.accessGeneration == ws.accessGeneration else { return nil }
        if let sel = selectedEntryID.flatMap({ id in
               IOSDocumentSceneController.flatten(sceneWorkspaceEntries).first { $0.id == id }
           }), sel.location.workspaceID == gr.workspaceID, sel.location.accessGeneration == gr.accessGeneration,
           WorkspaceRelativePath(spelling: sel.location.relativePath) != nil,
           case .available(canWrite: true) = sel.availability
        {
            if case .directory = sel.kind { return sel.location }
            if let parent = sel.location.parentDirectoryLocation { return parent }
        }
        return .init(workspaceID: gr.workspaceID, accessGeneration: gr.accessGeneration,
                     relativePath: "", fileURL: gr.rootURL, resourceID: nil)
    }

    func createDocument() {
        if let tgt = newFileTarget { perform { try await self.facade.createDocument(at: tgt) } }
    }

    @discardableResult func saveCurrentDocument() -> Task<Void, Never> {
        perform { _ = try await self.facade.saveCurrentDocument() }
    }

    @discardableResult func resolveExternal(_ choice: IOSExternalResolution) -> Task<Void, Never> {
        perform { try await self.facade.resolveExternal(choice) }
    }

    func reselectUnavailableDocument() {
        if chrome.status == .unavailable { surfaces.reselectUnavailableWorkspace?() }
    }

    @discardableResult func flushForBackground(assertion: IOSBackgroundFlushAssertion = .init()) -> Task<Void, Never> {
        if let existing = backgroundFlushTask { return existing }; var expired = false, box: Task<Void, Never>?
        assertion.begin { expired = true; box?.cancel() }
        let task = Task { @MainActor [weak self] in
            defer { self?.backgroundFlushTask = nil; assertion.end() }
            guard let self else { return }; _ = await facade.flushForBackground()
        }
        box = task; backgroundFlushTask = task; if expired { task.cancel() }; return task
    }

    @discardableResult private func perform(_ op: @escaping @MainActor () async throws -> Void) -> Task<Void, Never> {
        Task { @MainActor in
            do { try await op() } catch is CancellationError {} catch {
                showError("Couldn't Complete", IOSOperationFeedback.message(for: error))
            }
        }
    }
}

extension IOSShellSceneState {
    var canSearchWorkspace: Bool {
        guard chrome.hasWorkspace else { return false }; guard let curGrant = surfaces.currentGrant else { return true }
        guard let gr = curGrant(), let tree = workspaceSnapshot, gr.workspaceID == tree.workspaceID,
              gr.accessGeneration == tree.accessGeneration else { return false }; return gr.scope == .directory
    }

    func presentWorkspaceSearch() {
        if canSearchWorkspace { present(.workspaceSearch) }
    }

    func openWorkspaceSearchHit(_ hit: IOSWorkspaceSearchHit, in section: IOSWorkspaceSearchSection) {
        guard workspaceSearchActivation == nil else { return }; let loc = section.location
        let samePath: (IOSFileLocation) -> Bool = {
            $0.workspaceID == loc.workspaceID && $0.relativePath.utf8.elementsEqual(loc.relativePath.utf8)
        }
        workspaceSearchActivation = Task { @MainActor in
            defer { self.workspaceSearchActivation = nil; isActivatingWorkspaceSearch = false }
            isActivatingWorkspaceSearch = true
            if !(sceneSnapshot.document.map { samePath($0.location) } ?? false) {
                do { try await facade.openSelectedURL(loc.fileURL, scope: .singleFile) } catch is CancellationError {
                    return
                } catch { showError("Couldn't Open Match", IOSOperationFeedback.message(for: error)); return }
            }
            guard let stored = sceneSnapshot.document, samePath(stored.location), let ed = facade.capabilities.editor,
                  let sn = ed.captureSnapshot(), sn.revision.documentID == stored.revision.documentID
            else { workspaceSearch.statusText = "The match could not be selected."; return }
            let src = sn.document.text as NSString
            guard NSMaxRange(hit.range) <= src.length, src.substring(with: hit.range) == hit.matchedText else {
                workspaceSearch.statusText = "The file changed before the match could be selected."; return
            }
            guard ed.reveal(hit.range, expected: sn.revision) else {
                workspaceSearch.statusText = "The match could not be selected."; return
            }
            dismissPresentation(); navigateToDocument()
        }
    }

    func workspaceSearchEnvironment() -> IOSWorkspaceSearchEnvironment {
        let gr = surfaces.currentGrant?(), tree = workspaceSnapshot
        let same = gr != nil && gr?.workspaceID == tree?.workspaceID && gr?.accessGeneration == tree?.accessGeneration
        let open: IOSWorkspaceSearchOpenDocument? = sceneSnapshot.document.flatMap { stored in
            guard let tree, stored.location.workspaceID == tree.workspaceID else { return nil }
            let tx = (editorSnapshot?.revision.documentID == stored.revision.documentID
                ? editorSnapshot?.document.text : nil) ?? stored.document.text
            return .init(workspaceID: stored.location.workspaceID, relativePath: stored.location.relativePath, text: tx)
        }
        return .init(scope: same ? gr?.scope : nil, entries: tree?.entries ?? [], openDocument: open,
                     read: surfaces.readWorkspaceDocument ?? { _ in throw IOSWorkspaceFailure.unavailable },
                     beginSession: surfaces.beginWorkspaceSearchSession)
    }
}

@MainActor final class IOSBackgroundFlushAssertion {
    typealias Begin = @MainActor @Sendable (@escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    typealias End = @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void
    private var id: UIBackgroundTaskIdentifier = .invalid
    private let acquire: Begin, release: End
    private nonisolated static let defaultAcquire: Begin = {
        UIApplication.shared.beginBackgroundTask(withName: "Save document and recovery draft", expirationHandler: $0)
    }

    nonisolated init(acquire: @escaping Begin = IOSBackgroundFlushAssertion.defaultAcquire,
                     release: @escaping End = { UIApplication.shared.endBackgroundTask($0) })
    {
        self.acquire = acquire; self.release = release
    }

    func begin(onExpire: (@MainActor () -> Void)? = nil) {
        id = acquire { [weak self] in onExpire?(); self?.end() }
    }

    func end() {
        guard id != .invalid else { return }; let done = id; id = .invalid; release(done)
    }
}

enum IOSShellActionOutcome: Equatable {
    case performed, presentedSheet, unavailable, notFocused, disabled, focusRejected
}

@MainActor final class IOSShellActionRouter: ObservableObject {
    private static let readOnly: Set<IOSAuthoringActionID> = [.find, .nextMatch, .previousMatch, .useSelectionForFind]
    private let scene: IOSShellSceneState
    init(scene: IOSShellSceneState) {
        self.scene = scene
    }

    var actions: [IOSAuthoringAction] {
        scene.surfaces.authoring?.actions ?? []
    }

    func isEnabled(_ action: IOSAuthoringActionID) -> Bool {
        (Self.readOnly.contains(action) || scene.chrome.editorCanWrite)
            && (scene.surfaces.authoring?.isEnabled(action, snapshot: scene.editorSnapshot) ?? false)
    }

    @discardableResult func perform(_ action: IOSAuthoringActionID) -> IOSShellActionOutcome {
        if action == .find {
            guard scene.chrome.hasDocument else { return .unavailable }
            scene.present(.findReplace); return .presentedSheet
        }
        guard let prov = scene.surfaces.authoring else { return .unavailable }
        return runEditor(requireWrite: !Self.readOnly.contains(action),
                         check: { prov.isEnabled(action, snapshot: $0) }, op: { prov.perform(action, using: $0) })
    }

    @discardableResult func undo() -> IOSShellActionOutcome {
        runEditor(requireWrite: true, op: { $0.undo() })
    }

    @discardableResult func redo() -> IOSShellActionOutcome {
        runEditor(requireWrite: true, op: { $0.redo() })
    }

    private func runEditor(requireWrite: Bool, check: (IOSSourceEditorSnapshot) -> Bool = { $0.canWrite },
                           op: (any IOSSourceEditorControlling) -> Void) -> IOSShellActionOutcome
    {
        guard let ed = scene.facade.capabilities.editor else { return .unavailable }
        guard let sn = scene.editorSnapshot, sn.isFocused else { return .notFocused }
        guard !requireWrite || scene.chrome.editorCanWrite, check(sn) else { return .disabled }
        guard scene.claimCommandFocus() else { return .focusRejected }; op(ed); return .performed
    }
}
