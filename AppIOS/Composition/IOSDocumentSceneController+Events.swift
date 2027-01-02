import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKitContracts
import WorkspaceCore
import WorkspaceKitIOS

struct IOSCloudVersionReopenFailure: Error { let cause: any Error }

extension IOSDocumentSceneController {
    func publish() {
        let value = snapshot
        for entry in observers {
            entry.observation.handler?(value)
        }
    }

    func updateEditorAccess() {
        guard let handle, let bindingID, let state = documents.state(for: handle.identity) else { return }
        let retainedGen = editor.captureSnapshot().flatMap { $0.bindingID == bindingID ? $0.accessGeneration : nil }
            ?? state.accessGeneration
        let generation = grantIsCurrent ? state.accessGeneration : max(state.accessGeneration, retainedGen)
        editor.updateAccess(
            for: handle.identity, bindingID: bindingID, generation: generation,
            canWrite: state.canWrite && !transitioning && !isShuttingDown && grantIsCurrent &&
                currentGrant?.workspaceID == handle.location.workspaceID &&
                currentGrant?.accessGeneration == state.accessGeneration
        )
        if grantIsCurrent {
            reloadRelay.attach(
                documentID: handle.identity, bindingID: bindingID, accessGeneration: state.accessGeneration
            )
        } else {
            reloadRelay.detach()
        }
    }

    func documentEvent(_ event: IOSDocumentEvent) {
        guard let identity = handle?.identity else { return }
        switch event {
        case let .stateChanged(id, _, _) where id == identity:
            updateEditorAccess()
            publish()
        case let .snapshotChanged(value) where value.revision.documentID == identity:
            updateEditorAccess()
            publish()
            requestRender()
        case let .saveCompleted(receipt) where receipt.revision.documentID == identity:
            publish()
        case let .failed(id, _, _) where id == identity:
            updateEditorAccess()
            publish()
        case let .closed(id) where id == identity && !transitioning:
            clearInstallation()
            publish()
        default: break
        }
    }

    func workspaceEvent(_ event: IOSWorkspaceEvent) {
        if case let .invalidated(identity, _) = event, identity == provisionalGrantID {
            provisionalGrantInvalidated = true
        }
        guard let grant = currentGrant else { return }
        switch event {
        case let .snapshotChanged(updated)
            where updated.workspaceID == grant.workspaceID && updated.accessGeneration == grant.accessGeneration:
            workspaceSnapshot = updated
            publish()
        case let .invalidated(id, gen) where id == grant.workspaceID:
            grantIsCurrent = false
            renderTask?.cancel()
            workspaceSnapshot = nil
            if let handle, let bindingID {
                editor.updateAccess(for: handle.identity, bindingID: bindingID, generation: gen, canWrite: false)
                reloadRelay.detach()
                preview.render(handle.session.snapshot, identity: handle.identity, assetAccess: nil)
            }
            unavailableReason = "File access changed. Select the file or folder again."
            publish()
        case let .unavailable(id, _) where id == grant.workspaceID:
            unavailableReason = "The selected file provider is unavailable. Your edits are retained."
            publish()
        default: break
        }
    }

    func requestRender(immediate: Bool = false) {
        guard let handle, let bindingID else { return }
        let revision = IOSDocumentRevision(documentID: handle.identity, version: handle.session.version)
        if !immediate {
            if renderedRevision == revision { return }
            if pendingRenderRevision == revision, renderTask?.isCancelled == false { return }
        }
        pendingRenderRevision = revision
        renderTask?.cancel()
        renderTask = Task { @MainActor [weak self] in
            if !immediate {
                do { try await Task.sleep(nanoseconds: 150_000_000) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            pendingRenderRevision = nil
            renderTask = nil
            guard self.handle?.identity == handle.identity, self.bindingID == bindingID,
                  handle.session.version == revision.version else { return }
            let context = grantIsCurrent
                ? currentGrant.flatMap { $0.scope == .directory ? self.assetContext($0) : nil }
                : nil
            renderedRevision = revision
            preview.render(handle.session.snapshot, identity: handle.identity, assetAccess: context)
        }
    }

    func previewEvent(_ event: IOSPreviewEvent) {
        switch event {
        case .ready:
            requestRender(immediate: true)
        case let .relativeLinkRequested(identity, href) where identity == handle?.identity:
            openRelativeLink(href, from: identity)
        case let .checkboxRequested(revision, _, line, checked):
            applyPreviewCheckbox(revision: revision, line: line, checked: checked)
        case let .externalLinkRequested(url):
            if ["https", "http"].contains(url.scheme?.lowercased() ?? "") { openExternalURL?(url) }
        case .contentRuleUnavailable:
            noteContentRuleUnavailable()
        default: break
        }
    }

    private func openRelativeLink(_ href: String, from identity: IOSDocumentIdentity) {
        guard let base = handle?.location.fileURL,
              let url = URL(string: href, relativeTo: base)?.absoluteURL,
              let originBinding = bindingID else { return }
        Task { @MainActor [weak self] in
            guard let self, handle?.identity == identity, bindingID == originBinding else { return }
            do {
                try await openSelectedURL(url, scope: .singleFile)
                guard let handle, let location = documentLocation(for: url),
                      Self.sameLocation(handle.location, location) else { return }
                onPreviewDocumentOpened?()
            } catch is CancellationError {} catch {
                // Navigation failure is a presentation error. It cannot
                // revoke the current writer or overwrite a real access error.
                guard handle == nil || (handle?.identity == identity && bindingID == originBinding) else { return }
                onNavigationFailure?("The linked document could not be opened.")
            }
        }
    }

    /// True scene disconnection, never a transient sheet disappearance. Keep a
    /// retained writer and its admission if recovery/close cannot safely finish.
    func shutdown(transitionWait: Duration = .seconds(2)) async -> Bool {
        if isDisposed { return true }
        isShuttingDown = true
        updateEditorAccess()
        let deadline = ContinuousClock.now.advanced(by: transitionWait)
        while transitioning {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else {
                isShuttingDown = false
                updateEditorAccess()
                publish()
                return false
            }
            let finished = await waitForTransitionSignal(timeout: remaining)
            if !finished, Task.isCancelled {
                isShuttingDown = false
                updateEditorAccess()
                return false
            }
        }
        _ = await documents.flushForBackground()
        do {
            try await closeCurrent()
        } catch {
            isShuttingDown = false
            updateEditorAccess()
            return false
        }
        if let pending = pendingRecentNavigation {
            pendingRecentNavigation = nil
            pending.continuation.resume(throwing: CancellationError())
        }
        releaseCurrentGrant()
        renderTask?.cancel()
        reloadRelay.detach()
        documentObservation?.cancel()
        workspaceObservation?.cancel()
        editorObservation?.cancel()
        previewObservation?.cancel()
        preview.invalidate()
        isDisposed = true
        return true
    }

    private func waitForTransitionSignal(timeout: Duration) async -> Bool {
        guard transitioning else { return true }
        let waiterID = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            self?.resumeTransitionWaiter(waiterID)
        }
        defer { timeoutTask.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if !transitioning || Task.isCancelled {
                    continuation.resume()
                    return
                }
                transitionWaiters.append((id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeTransitionWaiter(waiterID) }
        }
        return !transitioning
    }

    private func resumeTransitionWaiter(_ id: UUID) {
        guard let index = transitionWaiters.firstIndex(where: { $0.id == id }) else { return }
        transitionWaiters.remove(at: index).continuation.resume()
    }

    func applyPreviewCheckbox(revision: IOSDocumentRevision, line: Int, checked: Bool) {
        guard !transitioning, grantIsCurrent, !isShuttingDown,
              let capture = editor.captureSnapshot(), capture.revision == revision,
              capture.bindingID == bindingID, capture.canWrite, !capture.hasMarkedText else { return }
        let source = capture.document.text
        guard let marker = MarkdownEditing.previewCheckboxStateRange(in: source, line: line) else { return }
        guard (source[marker] == "x" || source[marker] == "X") != checked else { return }
        // Files may replace a focused document while inactive. The tap, not
        // the old document's focus, claims the route for this binding.
        if !capture.isFocused {
            guard canClaimPreviewFocus(),
                  setCommandFocus(true, expected: revision.documentID, bindingID: capture.bindingID) else { return }
        }
        _ = editor.apply(IOSAuthorizedEdit(
            bindingID: capture.bindingID, baseRevision: capture.revision,
            selectionGeneration: capture.selectionGeneration, accessGeneration: capture.accessGeneration,
            result: MarkdownEditResult(
                replacementRange: NSRange(marker, in: source),
                replacementString: checked ? "x" : " ", newSelection: capture.selection
            ),
            undoActionName: "Toggle Checkbox"
        ))
    }

    func reviewVersions(_ identity: IOSDocumentIdentity) async throws -> IOSCloudVersionReview {
        guard handle?.identity == identity, let store = documents as? IOSUIDocumentStore else {
            throw IOSDocumentFailure.documentChanged
        }
        try beginTransition()
        updateEditorAccess()
        publish()
        defer { finishTransition() }
        return try await store.reviewCloudVersions(for: identity)
    }

    func chooseVersion(_ id: UUID, from review: IOSCloudVersionReview) async throws {
        guard let handle, handle.identity == review.revision.documentID, let store = documents as? IOSUIDocumentStore
        else { throw IOSDocumentFailure.documentChanged }
        try beginTransition()
        updateEditorAccess()
        publish()
        defer { finishTransition() }
        try await store.applyCloudVersion(id, from: review)
        do {
            try await closeCurrent()
            try await install(handle.location, initialText: nil)
        } catch {
            throw IOSCloudVersionReopenFailure(cause: error)
        }
    }
}
