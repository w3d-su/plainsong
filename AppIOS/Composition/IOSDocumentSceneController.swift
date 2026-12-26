import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKitContracts
import WorkspaceCore
import WorkspaceKitIOS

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
    var onNavigationFailure: ((String) -> Void)?
    var onPreviewUnavailable: ((String) -> Void)? {
        didSet { deliverPendingPreviewUnavailable() }
    }

    private var pendingPreviewUnavailableMessage: String?

    private(set) var currentGrant: IOSWorkspaceGrant?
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
        self.openDestinationFolder = openDestinationFolder ?? { url in
            try await workspace.open(selectedURL: url, scope: .directory)
        }
        self.admission = admission ?? IOSSceneWriterAdmission()
        capabilities = IOSSceneCapabilities(
            editor: editor, documents: documents, workspace: workspace, preview: preview, assets: assets
        )
        documentObservation = documents.observe { [weak self] in self?.documentEvent($0) }
        workspaceObservation = workspace.observe { [weak self] in self?.workspaceEvent($0) }
        editorObservation = editor.observe { [weak self] event in
            guard let self, case let .snapshotChanged(snapshot) = event,
                  snapshot.revision.documentID == handle?.identity,
                  snapshot.bindingID == bindingID else { return }
            let changedDocument = snapshot.revision != lastEditorRevision
                || snapshot.document.isDirty != lastEditorDirty
            if changedDocument {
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
            document: stored,
            documentState: state,
            workspace: workspaceSnapshot,
            unavailableReason: unavailableReason
        )
    }

    /// Only the explicit picker/OS Open URL path may mint a new grant. Browser
    /// rows and preview links use openSelectedURL and existing descriptors.
    func openPickedURL(_ url: URL, scope: IOSWorkspaceScope) async throws {
        try await waitForRecentTransition(preserving: nil)
        try beginTransition()
        defer { finishTransition() }
        try await closeCurrent()
        let oldGrant = currentGrant
        let grant = try await workspace.open(selectedURL: url, scope: scope)
        provisionalGrantID = grant.workspaceID
        provisionalGrantInvalidated = false
        defer {
            provisionalGrantID = nil
            provisionalGrantInvalidated = false
        }
        let fresh: IOSWorkspaceSnapshot
        do {
            fresh = try await workspace.refresh(grant)
            guard !provisionalGrantInvalidated,
                  fresh.workspaceID == grant.workspaceID,
                  fresh.accessGeneration == grant.accessGeneration
            else {
                throw IOSWorkspaceFailure.grantChanged
            }
        } catch {
            _ = workspace.invalidate(grant.workspaceID)
            throw error
        }
        let pickedLocation: IOSFileLocation?
        if scope == .singleFile {
            do {
                pickedLocation = try pickedDocumentLocation(for: url, in: fresh)
            } catch {
                if retainsPendingSelection(after: error, grant: grant, invalidated: provisionalGrantInvalidated) {
                    if let old = oldGrant, old.workspaceID != grant.workspaceID {
                        _ = workspace.invalidate(old.workspaceID)
                    }
                    currentGrant = grant
                    grantIsCurrent = true
                    workspaceSnapshot = fresh
                    clearUnavailableReasonForCurrentGrant()
                    publish()
                } else {
                    _ = workspace.invalidate(grant.workspaceID)
                }
                throw error
            }
        } else {
            pickedLocation = nil
        }
        if let old = oldGrant, old.workspaceID != grant.workspaceID {
            _ = workspace.invalidate(old.workspaceID)
        }
        guard !provisionalGrantInvalidated else {
            _ = workspace.invalidate(grant.workspaceID)
            throw IOSWorkspaceFailure.grantChanged
        }
        currentGrant = grant
        grantIsCurrent = true
        workspaceSnapshot = fresh
        // The new grant has passed refresh; retire errors from the old scope.
        // Clear before install can suspend and receive a new revocation.
        clearUnavailableReasonForCurrentGrant()
        publish()
        if let location = pickedLocation {
            do {
                try await install(location, initialText: nil)
            } catch {
                if handle == nil, !retainsPendingSelection(after: error, grant: grant) {
                    _ = workspace.invalidate(grant.workspaceID)
                    currentGrant = nil
                    grantIsCurrent = false
                    workspaceSnapshot = nil
                }
                throw error
            }
        }
    }

    func openSelectedURL(_ url: URL, scope: IOSWorkspaceScope) async throws {
        try await waitForRecentTransition(preserving: currentGrant)
        guard scope == .singleFile, let location = documentLocation(for: url) else {
            throw IOSDocumentFailure.access(.outsideGrant)
        }
        if let handle, Self.sameLocation(handle.location, location) {
            return
        }
        try beginTransition()
        defer { finishTransition() }
        try await closeCurrent()
        try await install(location, initialText: nil)
    }

    func createDocument(at parent: IOSFileLocation) async throws {
        let location = try newDocumentLocation(in: parent)
        try beginTransition()
        defer { finishTransition() }
        try await closeCurrent()
        try await install(location, initialText: "")
        if grantIsCurrent, let grant = currentGrant,
           let fresh = try? await workspace.refresh(grant),
           grantIsCurrent,
           currentGrant?.workspaceID == grant.workspaceID,
           currentGrant?.accessGeneration == grant.accessGeneration
        {
            workspaceSnapshot = fresh
        }
    }

    func saveCurrentDocument() async throws -> IOSSaveAcknowledgement {
        guard !transitioning, let handle else { throw IOSDocumentFailure.unavailable }
        // The store alone validates and rebases the captured acknowledgement.
        return try await documents.save(handle.identity)
    }

    func resolveExternal(_ choice: IOSExternalResolution) async throws {
        guard let handle else { throw IOSDocumentFailure.unavailable }
        // Reload installation already defers through the native relay while
        // composing. Navigation and copy transitions still refuse marked text.
        if case .reload = choice {
            try beginTransition(allowMarkedText: true)
        } else {
            try beginTransition()
        }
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
              currentGrant?.accessGeneration == grant.accessGeneration
        else {
            throw IOSWorkspaceFailure.grantChanged
        }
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
        guard allowMarkedText || editor.captureSnapshot()?.hasMarkedText != true else {
            throw IOSDocumentFailure.sourceChanged
        }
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
            editor.updateAccess(
                for: handle.identity, bindingID: bindingID,
                generation: documents.state(for: handle.identity)?.accessGeneration ?? handle.location.accessGeneration,
                canWrite: false
            )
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
        // A revocation received while close was suspended still describes this scope.
        guard grantIsCurrent else { return }
        unavailableReason = nil
    }

    func install(_ location: IOSFileLocation, initialText: String?) async throws {
        guard grantIsCurrent, let grant = currentGrant, location.workspaceID == grant.workspaceID,
              location.accessGeneration == grant.accessGeneration else { throw IOSWorkspaceFailure.grantChanged }
        let intent = IOSDocumentIdentity(rawValue: UUID())
        guard case let .success(reservation) = admission.begin(documentID: intent) else {
            throw IOSDocumentFailure.unavailable
        }
        var adopted = false
        defer {
            if !adopted {
                admission.end(reservation)
            }
        }
        let lease = try workspace.acquireLease(for: grant)
        isOpeningDocument = true
        publish()
        defer { isOpeningDocument = false }
        let opened: IOSDocumentHandle
        do {
            if let initialText {
                opened = try await documents.create(at: location, initialText: initialText, lease: lease)
            } else {
                opened = try await documents.open(location, lease: lease)
            }
        } catch {
            lease.release()
            throw error
        }
        // No suspension between replacing the opening reservation and attaching
        // the store-issued identity. The store is the sole session constructor.
        admission.end(reservation)
        guard case let .success(ticket) = admission.begin(documentID: opened.identity) else {
            _ = try? await documents.close(opened.identity)
            throw IOSDocumentFailure.unavailable
        }
        ownedTicket = ticket
        adopted = true
        handle = opened
        let binding = UUID()
        bindingID = binding
        let state = documents.state(for: opened.identity)
        lastEditorRevision = IOSDocumentRevision(documentID: opened.identity, version: opened.session.version)
        lastEditorDirty = opened.session.isDirty
        editor.attach(IOSSourceEditorDocumentBinding(
            bindingID: binding, identity: opened.identity, session: opened.session,
            accessGeneration: state?.accessGeneration ?? location.accessGeneration,
            canWrite: (state?.canWrite ?? false) && grantIsCurrent && !transitioning
        ))
        updateEditorAccess()
        renderedRevision = nil
        requestRender(immediate: true)
        publish()
        guard grantIsCurrent, !lease.isReleased, currentGrant?.workspaceID == grant.workspaceID,
              currentGrant?.accessGeneration == grant.accessGeneration
        else {
            // Keep the returned writer/session admitted and read-only until safe
            // close; never drop an asynchronously opened writer on revocation.
            throw IOSWorkspaceFailure.grantChanged
        }
    }

    func releaseCurrentGrant() {
        let grant = currentGrant
        currentGrant = nil
        grantIsCurrent = false
        workspaceSnapshot = nil
        if let grant {
            _ = workspace.invalidate(grant.workspaceID)
        }
    }

    /// Composition may replace authority only inside an admitted transition
    /// after the old writer safely closed. No await between proof and adoption.
    func adoptCurrentGrant(_ grant: IOSWorkspaceGrant, snapshot: IOSWorkspaceSnapshot) throws {
        guard transitioning, !isShuttingDown, !isDisposed,
              handle == nil, bindingID == nil, ownedTicket == nil, admission.active == nil,
              snapshot.workspaceID == grant.workspaceID, snapshot.accessGeneration == grant.accessGeneration
        else { throw IOSDocumentFailure.documentChanged }
        // Retiring the old scope can synchronously notify observers that revoke
        // this provisional scope. Prove authority after those callbacks, then
        // hold the proof through adoption so release-time revocation is observed
        // against the newly installed currentGrant.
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
        if let handle, let bindingID {
            editor.detach(expected: handle.identity, bindingID: bindingID)
        }
        if let ticket = ownedTicket {
            admission.end(ticket)
        }
        ownedTicket = nil
        handle = nil
        bindingID = nil
        renderedRevision = nil
        lastEditorRevision = nil
        lastEditorDirty = nil
    }

    func documentLocation(for url: URL) -> IOSFileLocation? {
        guard let entry = documentEntry(for: url), case .available = entry.availability else { return nil }
        return entry.location
    }

    func documentEntry(for url: URL) -> IOSWorkspaceEntry? {
        guard grantIsCurrent, let grant = currentGrant, let tree = workspaceSnapshot,
              tree.workspaceID == grant.workspaceID, tree.accessGeneration == grant.accessGeneration else { return nil }
        return Self.documentEntry(for: url, in: tree)
    }

    static func documentEntry(for url: URL, in tree: IOSWorkspaceSnapshot) -> IOSWorkspaceEntry? {
        guard url.isFileURL else { return nil }
        let targetPath = url.path(percentEncoded: false)
        return flatten(tree.entries).first {
            guard case .document = $0.kind else { return false }
            return $0.location.fileURL.isFileURL &&
                $0.location.fileURL.path(percentEncoded: false).utf8.elementsEqual(targetPath.utf8)
        }
    }

    static func flatten(_ entries: [IOSWorkspaceEntry]) -> [IOSWorkspaceEntry] {
        var result: [IOSWorkspaceEntry] = []
        result.reserveCapacity(entries.count)
        func walk(_ list: [IOSWorkspaceEntry]) {
            for entry in list {
                result.append(entry)
                if !entry.children.isEmpty {
                    walk(entry.children)
                }
            }
        }
        walk(entries)
        return result
    }

    static func sameLocation(_ lhs: IOSFileLocation, _ rhs: IOSFileLocation) -> Bool {
        lhs.workspaceID == rhs.workspaceID && lhs.accessGeneration == rhs.accessGeneration &&
            lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
    }
}

extension IOSDocumentSceneController {
    func pickedDocumentLocation(for url: URL, in tree: IOSWorkspaceSnapshot? = nil) throws -> IOSFileLocation {
        let entry = tree.map { Self.documentEntry(for: url, in: $0) } ?? documentEntry(for: url)
        guard let entry else { throw IOSDocumentFailure.access(.unsupportedType) }
        switch entry.availability {
        case .available: return entry.location
        case .downloading: throw IOSDocumentFailure.access(.downloading)
        case .offline: throw IOSDocumentFailure.access(.offline)
        case .unavailable: throw IOSDocumentFailure.access(.unavailable)
        case .removed: throw IOSDocumentFailure.access(.notFound)
        }
    }

    func retainsPendingSelection(
        after error: Error,
        grant: IOSWorkspaceGrant,
        invalidated: Bool = false
    ) -> Bool {
        let failure: IOSWorkspaceFailure? = if let documentFailure = error as? IOSDocumentFailure,
                                               case let .access(reason) = documentFailure
        {
            reason
        } else {
            error as? IOSWorkspaceFailure
        }
        guard failure == .downloading || failure == .offline, grant.scope == .singleFile, !invalidated else {
            return false
        }
        if currentGrant?.workspaceID == grant.workspaceID {
            return grantIsCurrent && currentGrant?.accessGeneration == grant.accessGeneration
        }
        return true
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
