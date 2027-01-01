import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKitContracts
import WorkspaceCore
import WorkspaceKitIOS

/// One scene admits one document writer. A second call is refused until that
/// ticket ends. URL, inode, and document-identifier equality are not inputs.
/// This value does not open a file, create a session, or install a provider.
struct IOSOpenDocumentAdmission: Equatable {
    /// One successful `begin`. A later admission of the same document is a different issuance.
    struct Ticket: Equatable {
        let issuance: UUID
        let documentID: IOSDocumentIdentity
    }

    enum Refusal: Equatable, Error { case writerAlreadyActive(Ticket) }
    private(set) var active: Ticket?

    mutating func begin(documentID: IOSDocumentIdentity) -> Result<Ticket, Refusal> {
        if let active { return .failure(.writerAlreadyActive(active)) }
        let ticket = Ticket(issuance: UUID(), documentID: documentID)
        active = ticket
        return .success(ticket)
    }

    /// Releases only this issuance. An older ticket for the same document leaves the later admission in place.
    mutating func end(_ ticket: Ticket) {
        if active == ticket { active = nil }
    }
}

/// Only opaque admission is process-wide for this single-window product. It
/// owns no document, source or grant. A retained discarded scene cannot permit
/// a recreated runtime to race its still-live UIDocument writer.
@MainActor
final class IOSSceneWriterAdmission {
    static let process = IOSSceneWriterAdmission()
    private var value = IOSOpenDocumentAdmission()
    var active: IOSOpenDocumentAdmission.Ticket? {
        value.active
    }

    func begin(documentID: IOSDocumentIdentity)
        -> Result<IOSOpenDocumentAdmission.Ticket, IOSOpenDocumentAdmission.Refusal>
    {
        value.begin(documentID: documentID)
    }

    func end(_ ticket: IOSOpenDocumentAdmission.Ticket) {
        value.end(ticket)
    }
}

@MainActor
final class IOSSceneObservation: IOSObservation {
    var handler: (@MainActor (IOSAppSceneSnapshot) -> Void)?
    var onCancel: (() -> Void)?

    init(handler: @escaping @MainActor (IOSAppSceneSnapshot) -> Void, onCancel: @escaping () -> Void) {
        self.handler = handler
        self.onCancel = onCancel
    }

    func cancel() {
        handler = nil
        onCancel?()
        onCancel = nil
    }
}

/// One scene, one admitted UIDocument writer, and the exact session attached to
/// the native editor. This class never maintains a second editable source.
@MainActor
final class IOSDocumentSceneController: IOSAppSceneControlling {
    let capabilities: IOSSceneCapabilities
    let documents: any IOSDocumentStore
    let workspace: any IOSWorkspaceAccessProviding
    let editor: any IOSSourceEditorBinding
    let preview: any IOSPreviewControlling
    let assetContext: (IOSWorkspaceGrant) -> PreviewAssetAccessContext?
    /// Production injects the non-persisting destination path; protocol doubles
    /// may use ordinary open without extending the frozen access contract.
    let openDestinationFolder: @MainActor (URL) async throws -> IOSWorkspaceGrant
    var openExternalURL: ((URL) -> Void)?
    var onPreviewDocumentOpened: (() -> Void)?
    var canClaimPreviewFocus: () -> Bool = { false }
    var onNavigationFailure: ((String) -> Void)?
    var onPreviewUnavailable: ((String) -> Void)? {
        didSet { deliverPendingPreviewUnavailable() }
    }

    private var pendingPreviewUnavailableMessage: String?
    var currentGrant: IOSWorkspaceGrant?
    var handle: IOSDocumentHandle?
    var bindingID: UUID?
    let admission: IOSSceneWriterAdmission
    var ownedTicket: IOSOpenDocumentAdmission.Ticket?
    var isShuttingDown = false
    var isDisposed = false
    var transitioning = false
    var recentTransitionActive = false
    var recentTransitionSuperseded = false
    var pendingRecentNavigation: IOSPendingRecentNavigation?
    var recoveryEpoch: UInt64 = 0
    var grantIsCurrent = false
    var workspaceSnapshot: IOSWorkspaceSnapshot?
    var unavailableReason: String?
    var observers: [(id: UUID, observation: IOSSceneObservation)] = []
    var documentObservation: (any IOSObservation)?
    var workspaceObservation: (any IOSObservation)?
    var editorObservation: (any IOSObservation)?
    var previewObservation: (any IOSObservation)?
    var renderTask: Task<Void, Never>?
    var pendingRenderRevision: IOSDocumentRevision?
    var renderedRevision: IOSDocumentRevision?
    var lastEditorRevision: IOSDocumentRevision?
    var lastEditorDirty: Bool?
    var isOpeningDocument = false
    var provisionalGrantID: IOSWorkspaceIdentity?
    var provisionalGrantInvalidated = false
    var transitionWaiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
    lazy var reloadRelay = IOSDocumentReloadRelay(documents: documents, editor: editor)
    /// `md` or `mdx`. Anything else stays Markdown so a bad setting cannot invent a type.
    var preferredNewDocumentExtension = "md"

    init(
        documents: any IOSDocumentStore,
        workspace: any IOSWorkspaceAccessProviding,
        editor: any IOSSourceEditorBinding,
        preview: any IOSPreviewControlling,
        assets: any IOSWorkspaceAssetWriting,
        admission: IOSSceneWriterAdmission? = nil,
        assetContext: @escaping (IOSWorkspaceGrant) -> PreviewAssetAccessContext?,
        openDestinationFolder: (@MainActor (URL) async throws -> IOSWorkspaceGrant)? = nil
    ) {
        self.documents = documents
        self.workspace = workspace
        self.editor = editor
        self.preview = preview
        self.assetContext = assetContext
        self.openDestinationFolder = openDestinationFolder ?? {
            try await workspace.open(selectedURL: $0, scope: .directory)
        }
        self.admission = admission ?? IOSSceneWriterAdmission()
        capabilities = IOSSceneCapabilities(
            editor: editor, documents: documents, workspace: workspace, preview: preview, assets: assets
        )
        documentObservation = documents.observe { [weak self] in self?.documentEvent($0) }
        workspaceObservation = workspace.observe { [weak self] in self?.workspaceEvent($0) }
        editorObservation = editor.observe { [weak self] event in
            guard let self, case let .snapshotChanged(snapshot) = event,
                  snapshot.revision.documentID == handle?.identity, snapshot.bindingID == bindingID else { return }
            if snapshot.revision != lastEditorRevision || snapshot.document.isDirty != lastEditorDirty {
                lastEditorRevision = snapshot.revision
                lastEditorDirty = snapshot.document.isDirty
                publish()
                requestRender()
            }
        }
        previewObservation = preview.observe { [weak self] in self?.previewEvent($0) }
    }

    var snapshot: IOSAppSceneSnapshot {
        let stored = handle.flatMap { documents.snapshot(for: $0.identity) }
        let state = handle.flatMap { documents.state(for: $0.identity) }
            ?? (isOpeningDocument ? currentGrant.map { .opening(accessGeneration: $0.accessGeneration) } : nil)
        return IOSAppSceneSnapshot(
            document: stored, documentState: state, workspace: workspaceSnapshot, unavailableReason: unavailableReason
        )
    }

    /// Observation can replay `contentRuleUnavailable` before production assigns
    /// `onPreviewUnavailable`. Keep the message until that callback exists.
    func noteContentRuleUnavailable() {
        pendingPreviewUnavailableMessage = PreviewNetworkPolicyFailure.userMessage
        deliverPendingPreviewUnavailable()
    }

    private func deliverPendingPreviewUnavailable() {
        guard let message = pendingPreviewUnavailableMessage, let onPreviewUnavailable else { return }
        pendingPreviewUnavailableMessage = nil
        onPreviewUnavailable(message)
    }

    func saveCurrentDocument() async throws -> IOSSaveAcknowledgement {
        guard !transitioning, let handle else { throw IOSDocumentFailure.unavailable }
        // The store alone validates and rebases the captured acknowledgement.
        return try await documents.save(handle.identity)
    }

    func resolveExternal(_ choice: IOSExternalResolution) async throws {
        guard let handle else { throw IOSDocumentFailure.unavailable }
        let allowMarkedText = if case .reload = choice { true } else { false }
        try beginTransition(allowMarkedText: allowMarkedText)
        updateEditorAccess()
        publish()
        defer { finishTransition() }
        try await documents.resolveExternal(handle.identity, choice: choice)
    }

    func flushForBackground() async -> [IOSDocumentFlushOutcome] {
        if let handle, let bindingID {
            editor.updateCommandFocus(for: handle.identity, bindingID: bindingID, isFocused: false)
        }
        return await documents.flushForBackground()
    }

    func refreshWorkspace() async throws {
        guard grantIsCurrent, let grant = currentGrant else { throw IOSWorkspaceFailure.unavailable }
        let fresh = try await workspace.refresh(grant)
        guard grantIsCurrent, currentGrant?.workspaceID == grant.workspaceID,
              currentGrant?.accessGeneration == grant.accessGeneration else { throw IOSWorkspaceFailure.grantChanged }
        workspaceSnapshot = fresh
        publish()
    }

    func setCommandFocus(_ focused: Bool, expected: IOSDocumentIdentity, bindingID: UUID) -> Bool {
        guard !transitioning, !isShuttingDown, handle?.identity == expected,
              self.bindingID == bindingID else { return false }
        editor.updateCommandFocus(for: expected, bindingID: bindingID, isFocused: focused)
        return editor.captureSnapshot()?.isFocused == focused
    }

    func observe(_ handler: @escaping @MainActor (IOSAppSceneSnapshot) -> Void) -> any IOSObservation {
        let token = UUID()
        let observation = IOSSceneObservation(handler: handler) { [weak self] in
            self?.observers.removeAll { $0.id == token }
        }
        observers.append((id: token, observation: observation))
        handler(snapshot)
        return observation
    }

    func beginTransition(allowMarkedText: Bool = false) throws {
        guard !transitioning, !isShuttingDown, !isDisposed else { throw IOSDocumentFailure.unavailable }
        guard allowMarkedText || editor.captureSnapshot()?.hasMarkedText != true
        else { throw IOSDocumentFailure.sourceChanged }
        recoveryEpoch &+= 1
        transitioning = true
    }

    func finishTransition() {
        transitioning = false
        let waiters = transitionWaiters
        transitionWaiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume()
        }
        updateEditorAccess()
        publish()
    }

    func closeCurrent() async throws {
        guard let handle else { return }
        renderTask?.cancel()
        if let bindingID {
            editor.updateCommandFocus(for: handle.identity, bindingID: bindingID, isFocused: false)
            let gen = documents.state(for: handle.identity)?.accessGeneration ?? handle.location.accessGeneration
            editor.updateAccess(for: handle.identity, bindingID: bindingID, generation: gen, canWrite: false)
        }
        switch try await documents.close(handle.identity) {
        case .closed:
            clearInstallation()
            clearUnavailableReasonForCurrentGrant()
        case .retained:
            guard let store = documents as? IOSUIDocumentStore else { throw IOSDocumentFailure.closeFailed }
            try await store.retireRetainedWriter(handle.identity, disconnecting: isShuttingDown)
            clearInstallation()
            clearUnavailableReasonForCurrentGrant()
        }
    }

    func clearUnavailableReasonForCurrentGrant() {
        if grantIsCurrent { unavailableReason = nil }
    }

    func releaseCurrentGrant() {
        let grant = currentGrant
        currentGrant = nil
        grantIsCurrent = false
        workspaceSnapshot = nil
        if let grant { _ = workspace.invalidate(grant.workspaceID) }
    }

    /// Composition may replace authority only inside an admitted transition
    /// after the old writer safely closed. No await between proof and adoption.
    func adoptCurrentGrant(_ grant: IOSWorkspaceGrant, snapshot: IOSWorkspaceSnapshot) throws {
        guard transitioning, !isShuttingDown, !isDisposed, handle == nil, bindingID == nil, ownedTicket == nil,
              admission.active == nil, snapshot.workspaceID == grant.workspaceID,
              snapshot.accessGeneration == grant.accessGeneration else { throw IOSDocumentFailure.documentChanged }
        releaseCurrentGrant()
        let proof = try workspace.acquireLease(for: grant)
        defer { proof.release() }
        currentGrant = grant
        grantIsCurrent = true
        workspaceSnapshot = snapshot
        clearUnavailableReasonForCurrentGrant()
    }

    func clearInstallation() {
        reloadRelay.detach()
        renderTask?.cancel()
        renderTask = nil
        pendingRenderRevision = nil
        if let handle, let bindingID { editor.detach(expected: handle.identity, bindingID: bindingID) }
        if let ticket = ownedTicket { admission.end(ticket) }
        ownedTicket = nil
        handle = nil
        bindingID = nil
        renderedRevision = nil
        lastEditorRevision = nil
        lastEditorDirty = nil
    }
}
