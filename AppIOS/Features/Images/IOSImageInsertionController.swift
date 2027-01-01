import EditorKitIOS
import Foundation
import MarkdownCore
import WorkspaceCore
import WorkspaceKitIOS

enum IOSImageCaptureBlock: Equatable {
    case needsDirectoryGrant
    case editorUnavailable(IOSEditRefusal)
    case destinationInvalid(IOSWorkspaceFailure)
}

enum IOSImageInsertionGuard {
    static let undoActionName = "Insert Image"

    static func captureBlock(
        snapshot: IOSSourceEditorSnapshot, destination: IOSFileLocation, grant: IOSWorkspaceGrant
    ) -> IOSImageCaptureBlock? {
        if grant.scope != .directory { return .needsDirectoryGrant }
        if grant.workspaceID != destination.workspaceID
            || grant.accessGeneration != destination.accessGeneration
            || snapshot.accessGeneration != grant.accessGeneration { return .destinationInvalid(.grantChanged) }
        if !isRelativeDocumentPath(destination.relativePath) { return .destinationInvalid(.invalidPath) }
        return editorBlock(snapshot).map { .editorUnavailable($0) }
    }

    static func editorBlock(_ snapshot: IOSSourceEditorSnapshot) -> IOSEditRefusal? {
        if !snapshot.isFocused { return .notFocused }
        if !snapshot.canWrite { return .readOnly }
        return snapshot.hasMarkedText ? .markedText : nil
    }

    static func refusal(captured: IOSSourceEditorSnapshot, current: IOSSourceEditorSnapshot) -> IOSEditRefusal? {
        if current.bindingID != captured.bindingID { return .bindingChanged }
        if current.revision.documentID != captured.revision.documentID { return .documentChanged }
        if current.revision.version != captured.revision.version { return .sourceChanged }
        if current.selectionGeneration != captured.selectionGeneration { return .selectionChanged }
        if current.accessGeneration != captured.accessGeneration { return .accessChanged }
        return editorBlock(current)
    }

    static func destinationFailure(
        _ asset: IOSStagedImageAsset, context: IOSImageInsertionContext
    ) -> IOSWorkspaceFailure? {
        if asset.operationID != context.operationID { return .indeterminate }
        let sameWorkspace = asset.targetLocation.workspaceID == context.destination.workspaceID
            && asset.targetLocation.workspaceID == context.grant.workspaceID
        let sameGen = asset.accessGeneration == context.destination.accessGeneration
            && asset.accessGeneration == context.grant.accessGeneration
        return (sameWorkspace && sameGen) ? nil : .grantChanged
    }

    static func authorizedEdit(context: IOSImageInsertionContext, relativePath: String) -> IOSAuthorizedEdit? {
        guard let path = insertionPath(relativePath) else { return nil }
        var replacement = SmartPaste.imageInsertion(relativePath: path)
        guard !replacement.isEmpty, replacement != "![]()" else { return nil }
        let text = context.editor.document.text
        var range = context.editor.selection
        guard range.location >= 0, range.length >= 0 else { return nil }
        let (end, endOverflow) = range.location.addingReportingOverflow(range.length)
        guard !endOverflow, end <= (text as NSString).length else { return nil }
        if let body = Frontmatter.bodyStart(in: text), range.location < body.utf16Offset || body.needsLineEnding {
            range = NSRange(location: body.utf16Offset, length: 0)
            let lead = body.needsLineEnding ? body.lineEnding : ""
            replacement = lead + replacement + body.lineEnding + body.lineEnding
        }
        let (location, overflow) = range.location.addingReportingOverflow((replacement as NSString).length)
        guard !overflow else { return nil }
        return IOSAuthorizedEdit(
            bindingID: context.editor.bindingID, baseRevision: context.editor.revision,
            selectionGeneration: context.editor.selectionGeneration, accessGeneration: context.editor.accessGeneration,
            result: MarkdownEditResult(
                replacementRange: range, replacementString: replacement,
                newSelection: NSRange(location: location, length: 0)
            ),
            undoActionName: undoActionName
        )
    }

    static func isRelativeDocumentPath(_ path: String) -> Bool {
        insertionPath(path) != nil
    }

    /// Markdown-parent-relative leaf path. URL prefix, absolute paths, and `..` are not authority.
    static func insertionPath(_ path: String) -> String? {
        guard !path.isEmpty,
              !path.unicodeScalars.contains(where: { $0.value < 0x20 }),
              !path.hasPrefix("/"), !path.contains("\\"), !path.contains("://")
        else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.isEmpty || parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) ? nil : path
    }
}

private enum IOSImageOperationPhase { case captured, importing, finished }

/// Persists through `IOSWorkspaceAssetWriting`, then submits one captured `IOSAuthorizedEdit`.
/// Accepted source commits ownership. Every other terminal path rolls the staged leaf back once.
/// Undo stays the native text edit: a later undo does not delete the image.
@MainActor
final class IOSImageInsertionController: IOSImageInsertionControlling {
    private enum TerminalAction: Sendable { case commit, rollback }
    private enum AssetTerminal: Sendable { case committed(IOSAssetCommitOutcome), rolledBack(IOSAssetRollbackOutcome) }

    private struct TerminalRequest: Sendable {
        var failure: IOSWorkspaceFailure?
        var refusal: IOSEditRefusal?
        var cancelled = false
        var applied: IOSDocumentRevision?
        var action: TerminalAction = .rollback

        static func rollback(
            failure: IOSWorkspaceFailure? = nil, refusal: IOSEditRefusal? = nil, cancelled: Bool = false
        ) -> TerminalRequest {
            TerminalRequest(failure: failure, refusal: refusal, cancelled: cancelled, applied: nil, action: .rollback)
        }
    }

    private final class OperationState {
        var phase: IOSImageOperationPhase = .captured
        var cancelRequested = false
        var staged: IOSStagedImageAsset?
        var activeTask: Task<Void, Never>?
        var terminalTask: Task<AssetTerminal, Never>?
        var earlyOutcome: IOSImageInsertionOutcome?
    }

    private let writer: any IOSWorkspaceAssetWriting
    private let normalizer: IOSImagePayloadNormalizer
    private var operations: [UUID: OperationState] = [:]

    init(writer: any IOSWorkspaceAssetWriting, normalizer: IOSImagePayloadNormalizer = IOSImagePayloadNormalizer()) {
        self.writer = writer
        self.normalizer = normalizer
    }

    func captureContext(
        using editor: any IOSSourceEditorControlling, destination: IOSFileLocation, grant: IOSWorkspaceGrant
    ) -> IOSImageInsertionContext? {
        guard let snapshot = editor.captureSnapshot(),
              IOSImageInsertionGuard.captureBlock(snapshot: snapshot, destination: destination, grant: grant) == nil
        else { return nil }
        let context = IOSImageInsertionContext(
            operationID: UUID(), editor: snapshot, destination: destination, grant: grant
        )
        operations[context.operationID] = OperationState()
        return context
    }

    func cancel(operationID: UUID) {
        guard let state = operations[operationID] else { return }
        state.cancelRequested = true
        state.activeTask?.cancel()
    }

    /// Load failed or the picker closed before persistence. No leaf exists to roll back.
    func discardUnstaged(operationID: UUID) {
        guard let state = operations[operationID], state.phase == .captured, state.staged == nil else { return }
        state.cancelRequested = true
        state.phase = .finished
        operations.removeValue(forKey: operationID)
    }

    func insert(
        bytes: Data, contentType: String, preferredFilename: String,
        context: IOSImageInsertionContext, using editor: any IOSSourceEditorControlling
    ) async -> IOSImageInsertionOutcome {
        guard let state = operations[context.operationID], state.phase == .captured else { return .cancelled }
        defer { if state.phase == .finished { operations.removeValue(forKey: context.operationID) } }
        state.phase = .importing
        if isCancelled(state) {
            state.phase = .finished
            return .cancelled
        }
        guard let payload = await normalize(
            bytes: bytes, contentType: contentType, filename: preferredFilename, state: state
        ) else { return state.earlyOutcome ?? .failed(.unsupportedType) }
        if isCancelled(state) {
            state.phase = .finished
            return .cancelled
        }
        switch await stageAsset(payload, context: context, state: state) {
        case let .failure(outcome): return outcome
        case let .success(staged): return await validateAndApply(staged, context: context, editor: editor, state: state)
        }
    }

    private func normalize(
        bytes: Data, contentType: String, filename: String, state: OperationState
    ) async -> IOSImageNormalizedPayload? {
        let normalizer = normalizer
        do {
            return try await Task.detached {
                try normalizer.normalize(bytes: bytes, contentType: contentType, preferredFilename: filename)
            }.value
        } catch let error as IOSImageNormalizationError {
            state.phase = .finished
            state.earlyOutcome = isCancelled(state) ? .cancelled : .failed(error.workspaceFailure)
        } catch is CancellationError {
            state.phase = .finished
            state.earlyOutcome = .cancelled
        } catch {
            state.phase = .finished
            state.earlyOutcome = isCancelled(state) ? .cancelled : .failed(.unsupportedType)
        }
        return nil
    }

    private enum StageResult {
        case success(IOSStagedImageAsset)
        case failure(IOSImageInsertionOutcome)
    }

    private func stageAsset(
        _ payload: IOSImageNormalizedPayload, context: IOSImageInsertionContext, state: OperationState
    ) async -> StageResult {
        let request = IOSImageAssetRequest(
            operationID: context.operationID, bytes: payload.bytes,
            contentType: payload.contentType, preferredFilename: payload.preferredFilename,
            destination: context.destination
        )
        do {
            let stageTask = Task { [writer] in try await writer.stage(request, grant: context.grant) }
            state.activeTask = Task { _ = try? await stageTask.value }
            defer { state.activeTask = nil }
            if state.cancelRequested { stageTask.cancel() }
            let staged = try await withTaskCancellationHandler {
                try await stageTask.value
            } onCancel: { stageTask.cancel() }
            state.staged = staged
            return .success(staged)
        } catch let failure as IOSAssetStageFailure {
            state.phase = .finished
            switch failure {
            case let .failed(reason): return .failure(.failed(reason))
            case let .retained(receipt): return .failure(.retained(receipt))
            }
        } catch is CancellationError {
            state.phase = .finished
            return .failure(.cancelled)
        } catch {
            state.phase = .finished
            return .failure(isCancelled(state) ? .cancelled : .failed(.coordinationFailed))
        }
    }

    private func validateAndApply(
        _ staged: IOSStagedImageAsset, context: IOSImageInsertionContext,
        editor: any IOSSourceEditorControlling, state: OperationState
    ) async -> IOSImageInsertionOutcome {
        if isCancelled(state) { return await complete(staged, state: state, request: .rollback(cancelled: true)) }
        do {
            try await writer.validate(staged)
        } catch {
            return await complete(staged, state: state, request: rollbackRequest(for: error, state: state))
        }
        if let rollback = preApplyRollback(staged: staged, context: context, editor: editor, state: state) {
            return await complete(staged, state: state, request: rollback)
        }
        guard let edit = IOSImageInsertionGuard.authorizedEdit(context: context, relativePath: staged.relativePath)
        else { return await complete(staged, state: state, request: .rollback(failure: .invalidPath)) }
        if isCancelled(state) { return await complete(staged, state: state, request: .rollback(cancelled: true)) }
        // Once source accepts the edit, commit ownership even if the caller is cancelled inside apply.
        switch editor.apply(edit) {
        case let .applied(revision):
            return await complete(staged, state: state, request: TerminalRequest(applied: revision, action: .commit))
        case let .refused(reason):
            return await complete(staged, state: state, request: .rollback(refusal: reason))
        }
    }

    private func rollbackRequest(for error: Error, state: OperationState) -> TerminalRequest {
        if isCancelled(state) || error is CancellationError { return .rollback(cancelled: true) }
        if let failure = error as? IOSWorkspaceFailure { return .rollback(failure: failure) }
        return .rollback(failure: .coordinationFailed)
    }

    private func preApplyRollback(
        staged: IOSStagedImageAsset, context: IOSImageInsertionContext,
        editor: any IOSSourceEditorControlling, state: OperationState
    ) -> TerminalRequest? {
        if isCancelled(state) { return .rollback(cancelled: true) }
        guard let current = editor.captureSnapshot() else { return .rollback(refusal: .unavailable) }
        if let refusal = IOSImageInsertionGuard.refusal(captured: context.editor, current: current) {
            return .rollback(refusal: refusal)
        }
        if let failure = IOSImageInsertionGuard.destinationFailure(staged, context: context) {
            return .rollback(failure: failure)
        }
        return nil
    }

    private func isCancelled(_ state: OperationState) -> Bool {
        if Task.isCancelled { state.cancelRequested = true }
        return state.cancelRequested
    }

    private func complete(
        _ asset: IOSStagedImageAsset, state: OperationState, request: TerminalRequest
    ) async -> IOSImageInsertionOutcome {
        let terminal: AssetTerminal
        if let existing = state.terminalTask {
            terminal = await existing.value
        } else {
            let writer = writer
            let task = Task.detached {
                switch request.action {
                case .commit: await AssetTerminal.committed(writer.commit(asset))
                case .rollback: await AssetTerminal.rolledBack(writer.rollback(asset))
                }
            }
            state.terminalTask = task
            state.phase = .finished
            terminal = await task.value
        }
        switch terminal {
        case let .committed(ownership):
            return request.applied.map { .inserted($0, ownership: ownership) } ?? .failed(.indeterminate)
        case .rolledBack(.removed):
            if let applied = request.applied {
                return .inserted(applied, ownership: .retained(IOSAssetRecoveryReceipt(
                    operationID: asset.operationID, targetLocation: asset.targetLocation,
                    ownershipToken: asset.ownershipToken, reason: .indeterminate
                )))
            }
            if let refusal = request.refusal { return .refused(refusal) }
            if let failure = request.failure { return .failed(failure) }
            return request.cancelled ? .cancelled : .failed(.indeterminate)
        case let .rolledBack(.retained(receipt)):
            return request.applied.map { .inserted($0, ownership: .retained(receipt)) } ?? .retained(receipt)
        }
    }
}
