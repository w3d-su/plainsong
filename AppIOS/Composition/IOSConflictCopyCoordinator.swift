import Combine
import EditorKitIOS
import Foundation
import MarkdownCore
import WorkspaceCore
import WorkspaceKitIOS

/// Captured source state is evidence for reading the retained in-memory source,
/// never authority to read or overwrite the unavailable original location.
enum IOSCopyOriginState: Equatable {
    case conflict(UInt64, UUID?, UUID?, IOSDocumentRevision?)
    case unavailable(UInt64, IOSDocumentFailure)

    init?(_ state: IOSDocumentState?) {
        switch state {
        case let .conflict(generation, recovery):
            self = .conflict(generation, recovery?.recordID, recovery?.operationID, recovery?.revision)
        case let .unavailable(generation, reason):
            self = .unavailable(generation, reason)
        default: return nil
        }
    }

    var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }
}

/// Immutable authority captured before presenting either sheet. This is not an
/// editable source or a second writer; the store still captures its own bytes.
@MainActor
struct IOSConflictCopyOrigin {
    let draftID: UUID
    let handle: IOSDocumentHandle
    let bindingID: UUID
    let revision: IOSDocumentRevision
    let source: String
    let isDirty: Bool
    let editorGeneration: UInt64
    let grant: IOSWorkspaceGrant
    let grantWasCurrent: Bool
    let state: IOSCopyOriginState

    init(controller: IOSDocumentSceneController, draftID: UUID) throws {
        guard !controller.transitioning, !controller.isDisposed, !controller.isShuttingDown,
              let handle = controller.handle, let bindingID = controller.bindingID, let grant = controller.currentGrant,
              let editor = controller.editor.captureSnapshot(), editor.bindingID == bindingID,
              editor.revision.documentID == handle.identity, !editor.hasMarkedText,
              let state = IOSCopyOriginState(controller.documents.state(for: handle.identity)),
              handle.location.workspaceID == grant.workspaceID,
              editor.revision.version == handle.session.version,
              Self.exact(editor.document.text, handle.session.text)
        else { throw IOSConflictCopyFailure.originChanged }
        if case let .conflict(gen, _, _, _) = state {
            guard controller.grantIsCurrent, gen == grant.accessGeneration,
                  gen == handle.location.accessGeneration, editor.accessGeneration == gen
            else { throw IOSConflictCopyFailure.originChanged }
        }
        self.draftID = draftID
        self.handle = handle
        self.bindingID = bindingID
        revision = editor.revision
        source = handle.session.text
        isDirty = handle.session.isDirty
        editorGeneration = editor.accessGeneration
        self.grant = grant
        grantWasCurrent = controller.grantIsCurrent
        self.state = state
    }

    static func exact(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8)
    }

    static func sameLocation(_ lhs: IOSFileLocation, _ rhs: IOSFileLocation) -> Bool {
        lhs.workspaceID == rhs.workspaceID && lhs.accessGeneration == rhs.accessGeneration &&
            exact(lhs.relativePath, rhs.relativePath) && lhs.fileURL.isFileURL && rhs.fileURL.isFileURL &&
            exact(lhs.fileURL.path(percentEncoded: false), rhs.fileURL.path(percentEncoded: false)) &&
            lhs.resourceID == rhs.resourceID
    }
}

/// A destination-only flow over the scene's existing access service and writer.
/// It never opens/replaces/closes the origin or resolves its external conflict.
@MainActor
final class IOSConflictCopyCoordinator: ObservableObject {
    @Published private(set) var draft: IOSConflictCopyDraft?
    @Published private(set) var pickerRequest: IOSConflictCopyPickerRequest?
    @Published private(set) var isSaving = false
    @Published var notice: IOSConflictCopyNotice?
    @Published var validationNotice: IOSConflictCopyNotice?
    @Published private(set) var lastOutcome: IOSConflictCopyOutcome?

    private let controller: IOSDocumentSceneController
    /// The copy flow ended, by cancel or by a finished copy.
    var onIdle: (() -> Void)?
    private var origin: IOSConflictCopyOrigin?
    private var activePickerID: UUID?
    /// The issuance one terminal delegate result may still consume. It outlives
    /// `pickerRequest`, which SwiftUI clears when the sheet dismisses.
    private var issuedPicker: IOSConflictCopyPickerRequest?
    private var copyTask: Task<IOSConflictCopyOutcome, Never>?
    private var awaitingDismissalID: UUID?
    private var dismissedDraftID: UUID?
    private var pendingTerminalNotice: IOSConflictCopyNotice?

    init(controller: IOSDocumentSceneController) {
        self.controller = controller
    }

    @discardableResult
    func requestSaveCopy() -> Bool {
        guard draft == nil, !isSaving else { return false }
        awaitingDismissalID = nil
        dismissedDraftID = nil
        pendingTerminalNotice = nil
        let id = UUID()
        do {
            let capture = try IOSConflictCopyOrigin(controller: controller, draftID: id)
            origin = capture
            lastOutcome = nil
            notice = nil
            validationNotice = nil
            draft = IOSConflictCopyDraft(
                id: id,
                suggestedFilename: IOSConflictCopyFilename.suggested(for: capture.handle.location.fileURL, issuance: id)
            )
            return true
        } catch {
            let outcome = IOSConflictCopyOutcome.refused(.originChanged, copyMayExist: false)
            lastOutcome = outcome
            notice = IOSConflictCopyFeedback.notice(for: outcome)
            return false
        }
    }

    func cancelDraft(_ id: UUID) {
        guard draft?.id == id, !isSaving else { return }
        pickerRequest = nil
        issuedPicker = nil
        origin = nil
        draft = nil
        validationNotice = nil
        lastOutcome = .cancelled
        onIdle?()
    }

    func requestFolderPicker(draftID: UUID, filename: String) -> IOSConflictCopyPickerRequest? {
        guard !isSaving, pickerRequest == nil, let capture = origin, capture.draftID == draftID else { return nil }
        do {
            try validateOrigin(capture, ownsTransition: false)
            let req = try IOSConflictCopyPickerRequest(
                id: UUID(), draftID: draftID, filename: IOSConflictCopyFilename.validate(filename)
            )
            issuedPicker = req
            pickerRequest = req
            validationNotice = nil
            return req
        } catch {
            let outcome = IOSConflictCopyOutcome.refused(
                (error as? IOSConflictCopyFailure) ?? .originChanged, copyMayExist: false
            )
            lastOutcome = outcome
            validationNotice = IOSConflictCopyFeedback.notice(for: outcome)
            return nil
        }
    }

    func cancelPicker(_ id: UUID) {
        if issuedPicker?.id == id {
            pickerRequest = nil
            issuedPicker = nil
        }
    }

    /// The sheet is gone; the delegate's pick or cancel has not arrived yet.
    func pickerPresentationEnded(_ id: UUID) {
        if pickerRequest?.id == id { pickerRequest = nil }
    }

    /// Cancellation cannot release a scope or the transition while a provider
    /// create is still draining. The normal completion path owns all cleanup.
    func cancelInFlightCopy() {
        copyTask?.cancel()
    }

    /// Consume the issuance synchronously so duplicate/late delegates cannot
    /// create two copies or attach a folder to a newer source capture.
    @discardableResult
    func completePicker(_ request: IOSConflictCopyPickerRequest, urls: [URL]) -> Task<IOSConflictCopyOutcome, Never>? {
        guard let issued = issuedPicker, issued.id == request.id, issued.draftID == request.draftID,
              IOSConflictCopyOrigin.exact(issued.filename, request.filename), request.draftID == draft?.id,
              let capture = origin, capture.draftID == request.draftID, !isSaving else { return nil }
        pickerRequest = nil
        issuedPicker = nil
        guard urls.count == 1, let url = urls.first, url.isFileURL else { return nil }
        isSaving = true
        activePickerID = request.id
        let task = Task { @MainActor [self] in await performCopy(request, folder: url, capture: capture) }
        copyTask = task
        return task
    }

    /// SwiftUI's actual sheet dismissal transfers a queued terminal notice to
    /// its sole presenter. Repeated or older onDismiss callbacks do nothing.
    func nameSheetDidDismiss(_ draftID: UUID) {
        if draft?.id == draftID, isSaving {
            // A scene/presentation teardown can precede provider completion.
            // Remember the real dismissal without releasing the scope early.
            dismissedDraftID = draftID
            return
        }
        guard awaitingDismissalID == draftID else { return }
        awaitingDismissalID = nil
        dismissedDraftID = nil
        notice = pendingTerminalNotice
        pendingTerminalNotice = nil
    }
}

private extension IOSConflictCopyCoordinator {
    struct StagedDestination {
        let grant: IOSWorkspaceGrant
        let lease: any IOSWorkspaceAccessLease
        let location: IOSFileLocation
    }

    func performCopy(
        _ request: IOSConflictCopyPickerRequest, folder: URL, capture: IOSConflictCopyOrigin
    ) async -> IOSConflictCopyOutcome {
        var destinationGrant: IOSWorkspaceGrant?
        var destinationLease: (any IOSWorkspaceAccessLease)?
        var ownsTransition = false
        var copyWasIssued = false
        defer { finishCopy(grant: destinationGrant, lease: destinationLease, ownsTransition: ownsTransition) }
        do {
            let staged = try await openDestination(
                folder: folder, filename: request.filename, capture: capture,
                grantSlot: &destinationGrant, leaseSlot: &destinationLease
            )
            // No await between the final capture check and acquiring this fence.
            // Existing controller entry points reject navigation/reload/resolve.
            try controller.beginTransition()
            ownsTransition = true
            controller.updateEditorAccess()
            controller.publish()
            try validateOrigin(capture, ownsTransition: true)
            try validateDestination(staged.grant, lease: staged.lease)
            copyWasIssued = true
            let receipt = try await controller.documents.saveCopy(
                capture.handle.identity, destination: staged.location, lease: staged.lease
            )
            try Task.checkCancellation()
            try validateOrigin(capture, ownsTransition: true)
            try validateDestination(staged.grant, lease: staged.lease)
            try verifyReceipt(receipt, destination: staged.location, capture: capture)
            let outcome = IOSConflictCopyOutcome.saved(filename: request.filename)
            queueTerminal(outcome)
            return outcome
        } catch {
            let outcome = IOSConflictCopyOutcome.refused(
                IOSConflictCopyFeedback.failure(error), copyMayExist: copyWasIssued
            )
            queueTerminal(outcome)
            return outcome
        }
    }

    func openDestination(
        folder: URL, filename: String, capture: IOSConflictCopyOrigin,
        grantSlot: inout IOSWorkspaceGrant?, leaseSlot: inout (any IOSWorkspaceAccessLease)?
    ) async throws -> StagedDestination {
        try Task.checkCancellation()
        try validateOrigin(capture, ownsTransition: false)
        let grant = try await controller.openDestinationFolder(folder)
        guard grant.workspaceID != capture.grant.workspaceID else { throw IOSConflictCopyFailure.destinationChanged }
        grantSlot = grant
        try Task.checkCancellation()
        try validateOrigin(capture, ownsTransition: false)
        guard grant.scope == .directory, grant.rootURL.isFileURL,
              IOSConflictCopyOrigin.exact(grant.rootURL.path(percentEncoded: false), folder.path(percentEncoded: false))
        else { throw IOSConflictCopyFailure.destinationChanged }
        let lease = try controller.workspace.acquireLease(for: grant)
        leaseSlot = lease
        let tree = try await controller.workspace.refresh(grant)
        try Task.checkCancellation()
        try validateOrigin(capture, ownsTransition: false)
        try validateDestination(grant, lease: lease)
        guard tree.workspaceID == grant.workspaceID, tree.accessGeneration == grant.accessGeneration else {
            throw IOSConflictCopyFailure.destinationChanged
        }
        guard !IOSDocumentSceneController.flatten(tree.entries).contains(where: {
            IOSConflictCopyOrigin.exact($0.location.relativePath, filename)
        }) else { throw IOSConflictCopyFailure.alreadyExists }
        let location = IOSFileLocation(
            workspaceID: grant.workspaceID, accessGeneration: grant.accessGeneration,
            relativePath: filename, fileURL: grant.rootURL.appendingPathComponent(filename), resourceID: nil
        )
        return StagedDestination(grant: grant, lease: lease, location: location)
    }

    func verifyReceipt(
        _ receipt: IOSSaveAcknowledgement, destination: IOSFileLocation, capture: IOSConflictCopyOrigin
    ) throws {
        guard receipt.revision == capture.revision,
              IOSConflictCopyOrigin.exact(receipt.savedText, capture.source),
              receipt.location.workspaceID == destination.workspaceID,
              receipt.location.accessGeneration == destination.accessGeneration,
              IOSConflictCopyOrigin.exact(receipt.location.relativePath, destination.relativePath),
              receipt.location.fileURL.isFileURL,
              IOSConflictCopyOrigin.exact(
                  receipt.location.fileURL.path(percentEncoded: false),
                  destination.fileURL.path(percentEncoded: false)
              )
        else { throw IOSConflictCopyFailure.sourceChanged }
    }

    func finishCopy(grant: IOSWorkspaceGrant?, lease: (any IOSWorkspaceAccessLease)?, ownsTransition: Bool) {
        lease?.release()
        if let grant { _ = controller.workspace.invalidate(grant.workspaceID) }
        if ownsTransition { controller.finishTransition() }
        let completedDraftID = draft?.id
        activePickerID = nil
        copyTask = nil
        isSaving = false
        pickerRequest = nil
        issuedPicker = nil
        awaitingDismissalID = completedDraftID
        validationNotice = nil
        draft = nil
        origin = nil
        onIdle?()
        if let id = completedDraftID, dismissedDraftID == id { nameSheetDidDismiss(id) }
    }

    func validateOrigin(_ capture: IOSConflictCopyOrigin, ownsTransition: Bool) throws {
        guard draft?.id == capture.draftID, !isSaving || activePickerID != nil,
              controller.transitioning == ownsTransition, !controller.isShuttingDown, !controller.isDisposed,
              controller.grantIsCurrent == capture.grantWasCurrent,
              let current = controller.handle, current.identity == capture.handle.identity,
              current.session === capture.handle.session, controller.bindingID == capture.bindingID,
              IOSConflictCopyOrigin.sameLocation(current.location, capture.handle.location),
              let grant = controller.currentGrant, grant.workspaceID == capture.grant.workspaceID,
              grant.accessGeneration == capture.grant.accessGeneration, grant.scope == capture.grant.scope,
              IOSConflictCopyOrigin.exact(
                  grant.rootURL.path(percentEncoded: false), capture.grant.rootURL.path(percentEncoded: false)
              ),
              let editor = controller.editor.captureSnapshot(), editor.bindingID == capture.bindingID,
              editor.revision.documentID == capture.handle.identity,
              editor.accessGeneration == capture.editorGeneration,
              !editor.hasMarkedText,
              IOSCopyOriginState(controller.documents.state(for: capture.handle.identity)) == capture.state
        else { throw IOSConflictCopyFailure.originChanged }
        guard editor.revision == capture.revision, current.session.version == capture.revision.version,
              current.session.isDirty == capture.isDirty,
              IOSConflictCopyOrigin.exact(current.session.text, capture.source),
              IOSConflictCopyOrigin.exact(editor.document.text, capture.source)
        else { throw IOSConflictCopyFailure.sourceChanged }
    }

    func validateDestination(_ grant: IOSWorkspaceGrant, lease: any IOSWorkspaceAccessLease) throws {
        guard !lease.isReleased, lease.grant.workspaceID == grant.workspaceID,
              lease.grant.accessGeneration == grant.accessGeneration, lease.grant.scope == .directory,
              IOSConflictCopyOrigin.exact(
                  lease.grant.rootURL.path(percentEncoded: false), grant.rootURL.path(percentEncoded: false)
              )
        else { throw IOSConflictCopyFailure.destinationChanged }
        // A retained lease is a drain obligation, not proof that its generation
        // is still authorized. Ask the same service for a fresh synchronous proof.
        let proof = try controller.workspace.acquireLease(for: grant)
        proof.release()
    }

    func queueTerminal(_ outcome: IOSConflictCopyOutcome) {
        lastOutcome = outcome
        pendingTerminalNotice = IOSConflictCopyFeedback.notice(
            for: outcome, sourceUnavailable: origin?.state.isUnavailable == true
        )
    }
}
