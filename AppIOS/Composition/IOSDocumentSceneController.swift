import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKitContracts
import WorkspaceCore
import WorkspaceKitIOS

struct IOSCloudVersionReopenFailure: Error { let cause: any Error }
struct IOSRecoveryRestoreFailure: Error { let cause: Error, previousDocumentClosed: Bool }
struct IOSRecoveryCreatedFileRefreshFailure: Error { let cause: Error }

struct IOSOpenDocumentAdmission: Equatable {
    struct Ticket: Equatable { let issuance: UUID, documentID: IOSDocumentIdentity }
    enum Refusal: Equatable, Error { case writerAlreadyActive(Ticket) }
    private(set) var active: Ticket?
    mutating func begin(documentID: IOSDocumentIdentity) -> Result<Ticket, Refusal> {
        if let active { return .failure(.writerAlreadyActive(active)) }
        let tk = Ticket(issuance: UUID(), documentID: documentID); active = tk; return .success(tk)
    }

    mutating func end(_ ticket: Ticket) {
        if active == ticket { active = nil }
    }
}

@MainActor final class IOSSceneWriterAdmission {
    typealias Ticket = IOSOpenDocumentAdmission.Ticket; typealias Refusal = IOSOpenDocumentAdmission.Refusal
    static let process = IOSSceneWriterAdmission()
    private var value = IOSOpenDocumentAdmission()
    var active: Ticket? {
        value.active
    }

    func begin(documentID: IOSDocumentIdentity) -> Result<Ticket, Refusal> {
        value.begin(documentID: documentID)
    }

    func end(_ ticket: Ticket) {
        value.end(ticket)
    }
}

@MainActor private final class IOSCallbackToken: IOSObservation {
    var onCancel: (() -> Void)?
    init(_ onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
    }

    func cancel() {
        onCancel?(); onCancel = nil
    }
}

@MainActor final class IOSDocumentSceneController: IOSAppSceneControlling {
    struct PendingRecent { let id: UUID, grant: IOSWorkspaceGrant?, continuation: CheckedContinuation<Void, Error> }
    let capabilities: IOSSceneCapabilities, documents: any IOSDocumentStore, workspace: any IOSWorkspaceAccessProviding
    let editor: any IOSSourceEditorBinding, preview: any IOSPreviewControlling, admission: IOSSceneWriterAdmission
    let assetContext: (IOSWorkspaceGrant) -> PreviewAssetAccessContext?
    let openDestinationFolder: @MainActor (URL) async throws -> IOSWorkspaceGrant
    var openExternalURL: ((URL) -> Void)?, onPreviewDocumentOpened: (() -> Void)?
    var onNavigationFailure: ((String) -> Void)?
    var onPreviewUnavailable: ((String) -> Void)? {
        didSet { if let msg = pendingUnavailable, let cb = onPreviewUnavailable { pendingUnavailable = nil; cb(msg) } }
    }

    private var pendingUnavailable: String?
    var currentGrant: IOSWorkspaceGrant?, handle: IOSDocumentHandle?, bindingID: UUID?
    var ownedTicket: IOSOpenDocumentAdmission.Ticket?, isShuttingDown = false, isDisposed = false
    var transitioning = false, recentTransitionActive = false, recentTransitionSuperseded = false
    var pendingRecentNavigation: PendingRecent?, recoveryEpoch: UInt64 = 0, grantIsCurrent = false
    var workspaceSnapshot: IOSWorkspaceSnapshot?, unavailableReason: String?, isOpeningDocument = false
    var observers: [(id: UUID, handler: @MainActor (IOSAppSceneSnapshot) -> Void)] = []
    var documentObservation: (any IOSObservation)?, workspaceObservation: (any IOSObservation)?
    var editorObservation: (any IOSObservation)?, previewObservation: (any IOSObservation)?
    var renderTask: Task<Void, Never>?, pendingRenderRevision: IOSDocumentRevision?
    var renderedRevision: IOSDocumentRevision?, lastEditorRevision: IOSDocumentRevision?, lastEditorDirty: Bool?
    var provisionalGrantID: IOSWorkspaceIdentity?, provisionalGrantInvalidated = false
    var transitionWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
    lazy var reloadRelay = IOSDocumentReloadRelay(documents: documents, editor: editor)
    var preferredNewDocumentExtension = "md"

    init(documents docs: any IOSDocumentStore, workspace ws: any IOSWorkspaceAccessProviding,
         editor ed: any IOSSourceEditorBinding, preview pr: any IOSPreviewControlling,
         assets: any IOSWorkspaceAssetWriting, admission: IOSSceneWriterAdmission? = nil,
         assetContext: @escaping (IOSWorkspaceGrant) -> PreviewAssetAccessContext?,
         openDestinationFolder: (@MainActor (URL) async throws -> IOSWorkspaceGrant)? = nil)
    {
        documents = docs; workspace = ws; editor = ed; preview = pr; self.assetContext = assetContext
        self.admission = admission ?? IOSSceneWriterAdmission()
        self.openDestinationFolder = openDestinationFolder ?? { try await ws.open(selectedURL: $0, scope: .directory) }
        capabilities = .init(editor: ed, documents: docs, workspace: ws, preview: pr, assets: assets)
        documentObservation = docs.observe { [weak self] in self?.documentEvent($0) }
        workspaceObservation = ws.observe { [weak self] in self?.workspaceEvent($0) }
        editorObservation = ed.observe { [weak self] ev in
            guard let self, case let .snapshotChanged(sn) = ev, sn.revision.documentID == handle?.identity,
                  sn.bindingID == bindingID, sn.revision != lastEditorRevision || sn.document.isDirty != lastEditorDirty
            else { return }
            lastEditorRevision = sn.revision; lastEditorDirty = sn.document.isDirty; publish(); requestRender()
        }
        previewObservation = pr.observe { [weak self] in self?.previewEvent($0) }
    }

    var snapshot: IOSAppSceneSnapshot {
        let doc = handle.flatMap { documents.snapshot(for: $0.identity) }, why = unavailableReason
        let st = handle.flatMap { documents.state(for: $0.identity) }
            ?? (isOpeningDocument ? currentGrant.map { .opening(accessGeneration: $0.accessGeneration) } : nil)
        return .init(document: doc, documentState: st, workspace: workspaceSnapshot, unavailableReason: why)
    }

    func saveCurrentDocument() async throws -> IOSSaveAcknowledgement {
        guard !transitioning, let handle else { throw IOSDocumentFailure.unavailable }
        return try await documents.save(handle.identity)
    }

    func resolveExternal(_ choice: IOSExternalResolution) async throws {
        guard let handle else { throw IOSDocumentFailure.unavailable }
        let allow = if case .reload = choice { true } else { false }
        try beginTransition(allowMarkedText: allow); updateEditorAccess(); publish(); defer { finishTransition() }
        try await documents.resolveExternal(handle.identity, choice: choice)
    }

    func flushForBackground() async -> [IOSDocumentFlushOutcome] {
        if let id = handle?.identity, let bd = bindingID {
            editor.updateCommandFocus(for: id, bindingID: bd, isFocused: false)
        }
        return await documents.flushForBackground()
    }

    func refreshWorkspace() async throws {
        guard grantIsCurrent, let gr = currentGrant else { throw IOSWorkspaceFailure.unavailable }
        let fresh = try await workspace.refresh(gr)
        guard grantIsCurrent, gr.sameAs(currentGrant) else { throw IOSWorkspaceFailure.grantChanged }
        workspaceSnapshot = fresh; publish()
    }

    func setCommandFocus(_ focused: Bool, expected: IOSDocumentIdentity, bindingID: UUID) -> Bool {
        guard !transitioning, !isShuttingDown, handle?.identity == expected,
              self.bindingID == bindingID else { return false }
        editor.updateCommandFocus(for: expected, bindingID: bindingID, isFocused: focused)
        return editor.captureSnapshot()?.isFocused == focused
    }

    func observe(_ handler: @escaping @MainActor (IOSAppSceneSnapshot) -> Void) -> any IOSObservation {
        let tok = UUID(); observers.append((id: tok, handler: handler)); handler(snapshot)
        return IOSCallbackToken { [weak self] in self?.observers.removeAll { $0.id == tok } }
    }

    func beginTransition(allowMarkedText: Bool = false) throws {
        guard !transitioning, !isShuttingDown, !isDisposed else { throw IOSDocumentFailure.unavailable }
        guard allowMarkedText || editor.captureSnapshot()?.hasMarkedText != true
        else { throw IOSDocumentFailure.sourceChanged }
        recoveryEpoch &+= 1; transitioning = true
    }

    func finishTransition() {
        transitioning = false; let waiters = transitionWaiters; transitionWaiters.removeAll()
        waiters.forEach { $0.continuation.resume() }; updateEditorAccess(); publish()
    }

    func closeCurrent() async throws {
        guard let hdl = handle else { return }; renderTask?.cancel()
        if let hdl = handle, let bid = bindingID {
            editor.updateCommandFocus(for: hdl.identity, bindingID: bid, isFocused: false)
            let gen = documents.state(for: hdl.identity)?.accessGeneration ?? hdl.location.accessGeneration
            editor.updateAccess(for: hdl.identity, bindingID: bid, generation: gen, canWrite: false)
        }
        if case .retained = try await documents.close(hdl.identity) {
            guard let store = documents as? IOSUIDocumentStore else { throw IOSDocumentFailure.closeFailed }
            try await store.retireRetainedWriter(hdl.identity, disconnecting: isShuttingDown)
        }
        clearInstallation(); if grantIsCurrent { unavailableReason = nil }
    }

    func releaseCurrentGrant() {
        let gr = currentGrant; currentGrant = nil; grantIsCurrent = false; workspaceSnapshot = nil
        if let gr { _ = workspace.invalidate(gr.workspaceID) }
    }

    func adoptCurrentGrant(_ gr: IOSWorkspaceGrant, snapshot: IOSWorkspaceSnapshot) throws {
        guard transitioning, !isShuttingDown, !isDisposed, handle == nil, bindingID == nil, ownedTicket == nil,
              admission.active == nil, snapshot.workspaceID == gr.workspaceID,
              snapshot.accessGeneration == gr.accessGeneration else { throw IOSDocumentFailure.documentChanged }
        releaseCurrentGrant(); let proof = try workspace.acquireLease(for: gr); defer { proof.release() }
        currentGrant = gr; grantIsCurrent = true; workspaceSnapshot = snapshot; unavailableReason = nil
    }

    func clearInstallation() {
        reloadRelay.detach(); renderTask?.cancel(); renderTask = nil; pendingRenderRevision = nil
        if let hdl = handle, let bid = bindingID { editor.detach(expected: hdl.identity, bindingID: bid) }
        if let tk = ownedTicket { admission.end(tk) }; ownedTicket = nil; handle = nil; bindingID = nil
        renderedRevision = nil; lastEditorRevision = nil; lastEditorDirty = nil
    }
}

extension IOSDocumentSceneController {
    func publish() {
        let val = snapshot; observers.forEach { $0.handler(val) }
    }

    func updateEditorAccess() {
        guard let hdl = handle, let bid = bindingID, let st = documents.state(for: hdl.identity) else { return }
        let ret = editor.captureSnapshot().flatMap { $0.bindingID == bid ? $0.accessGeneration : nil }
        let gen = grantIsCurrent ? st.accessGeneration : max(st.accessGeneration, ret ?? st.accessGeneration)
        let ok = st.canWrite && !transitioning && !isShuttingDown && grantIsCurrent
            && currentGrant?.workspaceID == hdl.location.workspaceID
            && currentGrant?.accessGeneration == st.accessGeneration
        editor.updateAccess(for: hdl.identity, bindingID: bid, generation: gen, canWrite: ok)
        if grantIsCurrent {
            reloadRelay.attach(documentID: hdl.identity, bindingID: bid, accessGeneration: st.accessGeneration)
        } else { reloadRelay.detach() }
    }

    func documentEvent(_ event: IOSDocumentEvent) {
        guard let id = handle?.identity else { return }
        switch event {
        case let .stateChanged(eid, _, _) where eid == id: updateEditorAccess(); publish()
        case let .snapshotChanged(val)
            where val.revision.documentID == id: updateEditorAccess(); publish(); requestRender()
        case let .saveCompleted(rec) where rec.revision.documentID == id: publish()
        case let .failed(eid, _, _) where eid == id: updateEditorAccess(); publish()
        case let .closed(eid) where eid == id && !transitioning: clearInstallation(); publish()
        default: break
        }
    }

    func workspaceEvent(_ event: IOSWorkspaceEvent) {
        if case let .invalidated(id, _) = event, id == provisionalGrantID { provisionalGrantInvalidated = true }
        guard let gr = currentGrant else { return }
        switch event {
        case let .snapshotChanged(upd) where upd.workspaceID == gr.workspaceID
            && upd.accessGeneration == gr.accessGeneration: workspaceSnapshot = upd; publish()
        case let .invalidated(id, gen) where id == gr.workspaceID:
            grantIsCurrent = false; renderTask?.cancel(); workspaceSnapshot = nil
            if let hdl = handle, let bid = bindingID {
                editor.updateAccess(for: hdl.identity, bindingID: bid, generation: gen, canWrite: false)
                reloadRelay.detach(); preview.render(hdl.session.snapshot, identity: hdl.identity, assetAccess: nil)
            }
            unavailableReason = "File access changed. Select the file or folder again."; publish()
        case let .unavailable(id, _) where id == gr.workspaceID:
            unavailableReason = "The selected file provider is unavailable. Your edits are retained."; publish()
        default: break
        }
    }

    func requestRender(immediate: Bool = false) {
        guard let hdl = handle, let bid = bindingID else { return }
        let rev = IOSDocumentRevision(documentID: hdl.identity, version: hdl.session.version)
        if !immediate, renderedRevision == rev || (pendingRenderRevision == rev && renderTask?.isCancelled == false) {
            return
        }
        pendingRenderRevision = rev; renderTask?.cancel()
        renderTask = Task { @MainActor [weak self] in
            if !immediate { do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return } }
            guard !Task.isCancelled, let self else { return }; pendingRenderRevision = nil; renderTask = nil
            guard handle?.identity == hdl.identity, bindingID == bid, hdl.session.version == rev.version else { return }
            let ctx = grantIsCurrent ? currentGrant.flatMap { $0.scope == .directory ? assetContext($0) : nil } : nil
            renderedRevision = rev; preview.render(hdl.session.snapshot, identity: hdl.identity, assetAccess: ctx)
        }
    }

    func previewEvent(_ event: IOSPreviewEvent) {
        switch event {
        case .ready: requestRender(immediate: true)
        case let .relativeLinkRequested(id, href) where id == handle?.identity: openRelativeLink(href, from: id)
        case let .checkboxRequested(rev, _, line, chk): applyPreviewCheckbox(revision: rev, line: line, checked: chk)
        case let .externalLinkRequested(url):
            if ["https", "http"].contains(url.scheme?.lowercased() ?? "") { openExternalURL?(url) }
        case .contentRuleUnavailable:
            let msg = PreviewNetworkPolicyFailure.userMessage
            if let cb = onPreviewUnavailable { cb(msg) } else { pendingUnavailable = msg }
        default: break
        }
    }

    private func openRelativeLink(_ href: String, from id: IOSDocumentIdentity) {
        guard let base = handle?.location.fileURL, let url = URL(string: href, relativeTo: base)?.absoluteURL,
              let origBind = bindingID else { return }
        Task { @MainActor [weak self] in
            guard let self, handle?.identity == id, bindingID == origBind else { return }
            do {
                try await openSelectedURL(url, scope: .singleFile)
                if let hdl = handle, let loc = documentLocation(for: url), Self.sameLocation(hdl.location, loc) {
                    onPreviewDocumentOpened?()
                }
            } catch is CancellationError {} catch {
                if handle == nil || (handle?.identity == id && bindingID == origBind) {
                    onNavigationFailure?("The linked document could not be opened.")
                }
            }
        }
    }

    func waitForRecentTransition(preserving gr: IOSWorkspaceGrant?) async throws {
        try Task.checkCancellation(); guard recentTransitionActive else { return }
        recentTransitionSuperseded = true; let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled { cont.resume(throwing: CancellationError()); return }
                let prev = pendingRecentNavigation
                pendingRecentNavigation = .init(id: id, grant: gr, continuation: cont)
                prev?.continuation.resume(throwing: CancellationError())
            }
            try Task.checkCancellation()
        } onCancel: { Task { @MainActor [weak self] in
            guard let self, let pend = pendingRecentNavigation, pend.id == id else { return }
            pendingRecentNavigation = nil; pend.continuation.resume(throwing: CancellationError())
        } }
    }

    func openRecent(recordID: UUID, using access: any IOSRecentWorkspaceAccess) async throws {
        guard workspace === access.workspaceProvider else { throw IOSWorkspaceFailure.outsideGrant }
        guard let item = access.recentItems().first(where: { $0.recordID == recordID })
        else { throw IOSWorkspaceFailure.notFound }
        guard item.status == .available else { throw IOSWorkspaceFailure.permissionDenied }
        try Task.checkCancellation(); try beginTransition()
        recentTransitionActive = true; recentTransitionSuperseded = false
        defer {
            recentTransitionActive = false; recentTransitionSuperseded = false
            let pend = pendingRecentNavigation; pendingRecentNavigation = nil
            finishTransition(); pend?.continuation.resume()
        }
        try await closeCurrent(); try checkRecentActive()
        let gr = try await access.restoreRecent(recordID: recordID)
        try await adoptRecentGrant(gr, item: item, recordID: recordID, access: access)
    }

    private func checkRecentActive() throws {
        try Task.checkCancellation(); guard !recentTransitionSuperseded else { throw CancellationError() }
        guard !isShuttingDown, !isDisposed else { throw IOSDocumentFailure.unavailable }
    }

    private func adoptRecentGrant(_ gr: IOSWorkspaceGrant, item: IOSRecentWorkspaceItem, recordID: UUID,
                                  access: any IOSRecentWorkspaceAccess) async throws
    {
        var adopted = false
        do {
            guard gr.scope == item.scope else { throw IOSWorkspaceFailure.outsideGrant }
            try checkRecentActive(); let fresh = try await workspace.refresh(gr); try checkRecentActive()
            guard access.recentItems().contains(where: { $0.recordID == recordID && $0.status == .available })
            else { throw IOSWorkspaceFailure.grantChanged }
            try adoptCurrentGrant(gr, snapshot: fresh); adopted = true
            if gr.scope == .singleFile { try await installRecentSingle(gr) }
        } catch {
            if !adopted {
                _ = workspace.invalidate(gr.workspaceID)
            } else if handle == nil, currentGrant?.workspaceID == gr.workspaceID {
                let keep = (error is CancellationError && grantIsCurrent && gr.sameAs(pendingRecentNavigation?.grant))
                    || (!Task.isCancelled && !recentTransitionSuperseded && !isShuttingDown && !isDisposed
                        && retainsPendingSelection(after: error, grant: gr))
                if !keep { releaseCurrentGrant() }
            }
            throw error
        }
    }

    private func installRecentSingle(_ gr: IOSWorkspaceGrant) async throws {
        try await install(pickedDocumentLocation(for: gr.rootURL))
        guard Task.isCancelled || recentTransitionSuperseded else { return }
        do { try await closeCurrent() } catch { _ = workspace.invalidate(gr.workspaceID); throw error }
        if !gr.sameAs(pendingRecentNavigation?.grant) { releaseCurrentGrant() }; throw CancellationError()
    }
}
