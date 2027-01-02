import EditorKitIOS
import Foundation
import MarkdownCore
import WorkspaceCore
import WorkspaceKitIOS

/// One pending explicit navigation, carrying only the already-held grant that
/// a Files row needs. It cannot mint authority or revive an invalidated scope.
@MainActor
struct IOSPendingRecentNavigation {
    let id: UUID
    let grant: IOSWorkspaceGrant?
    let continuation: CheckedContinuation<Void, Error>
    func preserves(_ current: IOSWorkspaceGrant) -> Bool {
        grant?.workspaceID == current.workspaceID && grant?.accessGeneration == current.accessGeneration
    }
}

/// An immutable proposal, never authority to write the recovery record's old path.
@MainActor
struct IOSRecoveryRestoreCapture {
    let record: IOSRecoveryRecord
    let epoch: UInt64
    let session: DocumentSession?
    let identity: IOSDocumentIdentity?
    let bindingID: UUID?
    let editorGeneration: UInt64?
    let version: Int?
    let source: String?
    let location: IOSFileLocation?
    let grant: IOSWorkspaceGrant?
    let grantWasCurrent: Bool
    let destinationID = UUID()

    var filename: String {
        let path = String(bytes: record.relativePathUTF8, encoding: .utf8) ?? ""
        let leaf = (WorkspaceRelativePath(spelling: path) != nil ? (path as NSString)
            .lastPathComponent : "") as NSString
        let suffix = leaf.pathExtension.lowercased() == "mdx" ? "mdx" : "md"
        // Display metadata suggests a new leaf only; it grants no path authority.
        // Bound UTF-8 bytes, not Character count, leaving space below NAME_MAX
        // for the recovery marker, issuance suffix and file extension.
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        var stem = ""
        var byteCount = 0
        for character in leaf.deletingPathExtension {
            let part = String(character)
            guard !part.unicodeScalars.contains(where: { forbidden.contains($0) }) else { continue }
            guard byteCount + part.utf8.count <= 180 else { break }
            stem.append(character)
            byteCount += part.utf8.count
        }
        stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = stem.isEmpty ? "Recovered" : "\(stem)-Recovered"
        return "\(prefix)-\(destinationID.uuidString.prefix(8).lowercased()).\(suffix)"
    }
}

/// The original writer safely closed before destination creation failed. This
/// is distinct from an early refusal that preserves the installed document.
struct IOSRecoveryRestoreFailure: Error {
    let cause: Error
    let previousDocumentClosed: Bool
}

/// The file and admitted writer already exist; only the Files readback failed.
struct IOSRecoveryCreatedFileRefreshFailure: Error { let cause: Error }

extension IOSDocumentSceneController {
    /// A picker/OS URL or Files row supersedes a suspended Recent operation.
    /// Wait for its provider and any safe close to drain, retaining only the
    /// latest request. Other scene transitions keep their existing busy refusal.
    func waitForRecentTransition(preserving grant: IOSWorkspaceGrant?) async throws {
        try Task.checkCancellation()
        guard recentTransitionActive else { return }
        recentTransitionSuperseded = true
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let previous = pendingRecentNavigation
                pendingRecentNavigation = IOSPendingRecentNavigation(id: id, grant: grant, continuation: continuation)
                previous?.continuation.resume(throwing: CancellationError())
            }
            try Task.checkCancellation()
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelRecentNavigation(id) }
        }
    }

    func checkRecentTransition() throws {
        try Task.checkCancellation()
        guard !recentTransitionSuperseded else { throw CancellationError() }
    }

    func finishRecentTransition() {
        recentTransitionActive = false
        recentTransitionSuperseded = false
        let pending = pendingRecentNavigation
        pendingRecentNavigation = nil
        finishTransition()
        pending?.continuation.resume()
    }

    private func cancelRecentNavigation(_ id: UUID) {
        guard let pending = pendingRecentNavigation, pending.id == id else { return }
        pendingRecentNavigation = nil
        pending.continuation.resume(throwing: CancellationError())
    }

    /// Restores only an opaque record from this scene's existing access service.
    func openRecent(recordID: UUID, using access: any IOSRecentWorkspaceAccess) async throws {
        guard workspace === access.workspaceProvider else { throw IOSWorkspaceFailure.outsideGrant }
        guard let item = access.recentItems().first(where: { $0.recordID == recordID }) else {
            throw IOSWorkspaceFailure.notFound
        }
        guard item.status == .available else { throw IOSWorkspaceFailure.permissionDenied }
        try Task.checkCancellation()
        try beginTransition()
        recentTransitionActive = true
        recentTransitionSuperseded = false
        defer { finishRecentTransition() }
        try await closeCurrent()
        try checkRecentTransition()
        guard !isShuttingDown, !isDisposed else { throw IOSDocumentFailure.unavailable }
        let grant = try await access.restoreRecent(recordID: recordID)
        try await adoptRecentGrant(grant, item: item, recordID: recordID, access: access)
    }

    private func adoptRecentGrant(
        _ grant: IOSWorkspaceGrant, item: IOSRecentWorkspaceItem,
        recordID: UUID, access: any IOSRecentWorkspaceAccess
    ) async throws {
        var adopted = false
        do {
            guard grant.scope == item.scope else { throw IOSWorkspaceFailure.outsideGrant }
            try checkRecentTransition()
            guard !isShuttingDown, !isDisposed else { throw IOSDocumentFailure.unavailable }
            let fresh = try await workspace.refresh(grant)
            try checkRecentTransition()
            guard !isShuttingDown, !isDisposed,
                  access.recentItems().contains(where: { $0.recordID == recordID && $0.status == .available })
            else { throw IOSWorkspaceFailure.grantChanged }
            // No await between the final context guards and atomic grant adoption.
            try adoptCurrentGrant(grant, snapshot: fresh)
            adopted = true
            if grant.scope == .singleFile { try await installRecentSingleFile(grant) }
        } catch {
            cleanupFailedRecent(error: error, grant: grant, adopted: adopted)
            throw error
        }
    }

    private func installRecentSingleFile(_ grant: IOSWorkspaceGrant) async throws {
        let location = try pickedDocumentLocation(for: grant.rootURL)
        try await install(location, initialText: nil)
        guard Task.isCancelled || recentTransitionSuperseded else { return }
        do { try await closeCurrent() } catch {
            _ = workspace.invalidate(grant.workspaceID)
            throw error
        }
        if pendingRecentNavigation?.preserves(grant) != true { releaseCurrentGrant() }
        throw CancellationError()
    }

    private func cleanupFailedRecent(error: Error, grant: IOSWorkspaceGrant, adopted: Bool) {
        if !adopted {
            _ = workspace.invalidate(grant.workspaceID)
            return
        }
        guard handle == nil, currentGrant?.workspaceID == grant.workspaceID else { return }
        let keepSelected = error is CancellationError && grantIsCurrent
            && pendingRecentNavigation?.preserves(grant) == true
        let keepPending = !Task.isCancelled && !recentTransitionSuperseded && !isShuttingDown && !isDisposed
            && retainsPendingSelection(after: error, grant: grant)
        if !keepSelected, !keepPending { releaseCurrentGrant() }
    }

    func captureRecoveryRestore(_ record: IOSRecoveryRecord) throws -> IOSRecoveryRestoreCapture {
        guard !transitioning, !isShuttingDown, !isDisposed,
              editor.captureSnapshot()?.hasMarkedText != true else { throw IOSDocumentFailure.unavailable }
        let snapshot = editor.captureSnapshot()
        if let handle {
            guard snapshot?.bindingID == bindingID, snapshot?.revision.documentID == handle.identity else {
                throw IOSDocumentFailure.documentChanged
            }
        }
        return IOSRecoveryRestoreCapture(
            record: record, epoch: recoveryEpoch, session: handle?.session, identity: handle?.identity,
            bindingID: bindingID, editorGeneration: handle == nil ? nil : snapshot?.accessGeneration,
            version: handle?.session.version, source: handle?.session.text, location: handle?.location,
            grant: currentGrant, grantWasCurrent: grantIsCurrent
        )
    }

    /// Reads the selected draft again, safely closes the old writer, then creates
    /// a different file through the same store. The recovery record is retained.
    func restoreRecovery(
        _ capture: IOSRecoveryRestoreCapture, in folder: URL,
        loadRecord: @MainActor (UUID) async throws -> IOSRecoveryRecord,
        isCurrent: @MainActor () -> Bool
    ) async throws {
        try validateRecoveryOrigin(capture, epoch: capture.epoch, afterClose: false, isCurrent: isCurrent)
        try beginTransition()
        let epoch = recoveryEpoch
        updateEditorAccess()
        defer { finishTransition() }
        var destination: IOSWorkspaceGrant?
        var adoptedDestination = false
        defer { if !adoptedDestination, let destination { _ = workspace.invalidate(destination.workspaceID) } }
        let record = try await loadRecord(capture.record.recordID)
        try validateRecoveryOrigin(capture, epoch: epoch, afterClose: false, isCurrent: isCurrent)
        guard record == capture.record, ExactSourceText.matches(record.source, capture.record.source),
              ExactSourceText.matches(record.baseline, capture.record.baseline)
        else { throw IOSDocumentFailure.sourceChanged }
        let prepared = try await prepareRecoveryDestination(
            folder: folder, capture: capture, epoch: epoch, isCurrent: isCurrent, destination: &destination
        )
        try await closeCurrent()
        try validateRecoveryOrigin(capture, epoch: epoch, afterClose: true, isCurrent: isCurrent)
        try adoptCurrentGrant(prepared.grant, snapshot: prepared.tree)
        adoptedDestination = true
        try await installRecoveredDocument(
            location: prepared.location, record: record, capture: capture, epoch: epoch, isCurrent: isCurrent
        )
    }

    private struct RecoveryDestination {
        let grant: IOSWorkspaceGrant
        let tree: IOSWorkspaceSnapshot
        let location: IOSFileLocation
    }

    private func prepareRecoveryDestination(
        folder: URL, capture: IOSRecoveryRestoreCapture, epoch: UInt64,
        isCurrent: @MainActor () -> Bool, destination: inout IOSWorkspaceGrant?
    ) async throws -> RecoveryDestination {
        let grant = try await openDestinationFolder(folder)
        destination = grant
        try validateRecoveryOrigin(capture, epoch: epoch, afterClose: false, isCurrent: isCurrent)
        let tree = try await workspace.refresh(grant)
        try validateRecoveryOrigin(capture, epoch: epoch, afterClose: false, isCurrent: isCurrent)
        guard tree.workspaceID == grant.workspaceID, tree.accessGeneration == grant.accessGeneration else {
            throw IOSWorkspaceFailure.grantChanged
        }
        let location = IOSFileLocation(
            workspaceID: grant.workspaceID, accessGeneration: grant.accessGeneration,
            relativePath: capture.filename, fileURL: grant.rootURL.appendingPathComponent(capture.filename),
            resourceID: nil
        )
        guard !Self.flatten(tree.entries)
            .contains(where: { $0.location.relativePath.utf8.elementsEqual(location.relativePath.utf8) })
        else { throw IOSDocumentFailure.access(.alreadyExists) }
        // A synchronous lease admission proves the provisional grant is live.
        let probe = try workspace.acquireLease(for: grant)
        probe.release()
        return RecoveryDestination(grant: grant, tree: tree, location: location)
    }

    private func installRecoveredDocument(
        location: IOSFileLocation, record: IOSRecoveryRecord, capture: IOSRecoveryRestoreCapture,
        epoch: UInt64, isCurrent: @MainActor () -> Bool
    ) async throws {
        do {
            try await install(location, initialText: record.source)
            guard isCurrent(), recoveryEpoch == epoch, !isShuttingDown, !isDisposed else {
                throw IOSDocumentFailure.documentChanged
            }
            do { try await refreshWorkspace() } catch { throw IOSRecoveryCreatedFileRefreshFailure(cause: error) }
            guard isCurrent(), recoveryEpoch == epoch, !isShuttingDown, !isDisposed else {
                throw IOSDocumentFailure.documentChanged
            }
        } catch {
            if handle == nil {
                releaseCurrentGrant()
                if capture.grant != nil || capture.identity != nil {
                    throw IOSRecoveryRestoreFailure(cause: error, previousDocumentClosed: capture.identity != nil)
                }
            }
            throw error
        }
    }

    private func validateRecoveryOrigin(
        _ capture: IOSRecoveryRestoreCapture, epoch: UInt64, afterClose: Bool, isCurrent: @MainActor () -> Bool
    ) throws {
        guard isCurrent(), recoveryEpoch == epoch, !isShuttingDown, !isDisposed else {
            throw IOSDocumentFailure.documentChanged
        }
        if let session = capture.session {
            guard session.version == capture.version,
                  capture.source.map({ ExactSourceText.matches(session.text, $0) }) == true
            else { throw IOSDocumentFailure.sourceChanged }
        }
        if afterClose {
            guard handle == nil, bindingID == nil, ownedTicket == nil, admission.active == nil else {
                throw IOSDocumentFailure.documentChanged
            }
        } else {
            guard handle?.identity == capture.identity, bindingID == capture.bindingID,
                  handle?.session === capture.session else { throw IOSDocumentFailure.documentChanged }
            if let identity = capture.identity {
                let editorSnap = editor.captureSnapshot()
                guard editorSnap?.bindingID == capture.bindingID, editorSnap?.revision.documentID == identity,
                      editorSnap?.revision.version == capture.version,
                      editorSnap?.accessGeneration == capture.editorGeneration
                else { throw IOSDocumentFailure.documentChanged }
            }
            if let loc = capture.location, let cur = handle?.location, !Self.sameLocation(loc, cur) {
                throw IOSDocumentFailure.documentChanged
            }
        }
        guard grantIsCurrent == capture.grantWasCurrent,
              currentGrant?.workspaceID == capture.grant?.workspaceID,
              currentGrant?.accessGeneration == capture.grant?.accessGeneration,
              currentGrant?.scope == capture.grant?.scope,
              currentGrant.map({ Data($0.rootURL.path(percentEncoded: false).utf8) }) ==
              capture.grant.map({ Data($0.rootURL.path(percentEncoded: false).utf8) })
        else { throw IOSWorkspaceFailure.grantChanged }
    }
}
