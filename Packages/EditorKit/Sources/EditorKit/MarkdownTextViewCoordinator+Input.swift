import AppKit
import MarkdownCore
import STTextView

// MARK: - Writer Activation & Text Delegate

@MainActor
extension MarkdownTextViewCoordinator {
    @discardableResult
    func performPreflightedTextMutation(in textView: STTextView, _ mutation: () -> Void) -> Bool {
        guard !isUpdating, preflightTextMutation(in: textView) else { return false }
        withWriterAuthorizedTextMutation(in: textView, mutation)
        return true
    }

    func applyPreflightedEditingBehavior(_ proposal: EditingBehaviorProposal, to textView: STTextView) -> Bool {
        guard case .textMutation = proposal else {
            return EditingBehaviorsSupport.apply(proposal, to: textView, editingGuard: editingBehaviorGuard)
        }
        return withWriterAuthorizedTextMutation(in: textView) {
            EditingBehaviorsSupport.apply(proposal, to: textView, editingGuard: editingBehaviorGuard)
        }
    }

    func preflightTextMutation(in textView: STTextView, allowsPendingStalePublication: Bool = false) -> Bool {
        if allowsPendingStalePublication, isSourceSynchronizationPending, !installedDocument.isSourceRevisionCurrent() {
            return true
        }
        return requestWriterActivation(in: textView)
    }

    func beginAsynchronousTextMutationLease(in textView: STTextView) -> Bool {
        guard !isUpdating, !isSourceSynchronizationPending, preflightTextMutation(in: textView) else { return false }
        let wasPending = hasPendingWriterLease
        asynchronousTextMutationLeaseCount += 1
        if !wasPending {
            installedDocument.reportPendingSource(
                EditorDocumentPendingSourceEvent.began, installationID: documentBindingInstallationID
            )
        }
        return true
    }

    func endAsynchronousTextMutationLease() {
        guard asynchronousTextMutationLeaseCount > 0 else { return }
        asynchronousTextMutationLeaseCount -= 1
        guard !hasPendingWriterLease else { return }
        installedDocument.reportPendingSource(
            EditorDocumentPendingSourceEvent.synchronized, installationID: documentBindingInstallationID
        )
        scheduleDeferredDocumentTransitionRetry()
    }

    func beginSourceSynchronizationPending() {
        guard !isSourceSynchronizationPending else { return }
        let wasPending = hasPendingWriterLease
        isSourceSynchronizationPending = true
        if !wasPending {
            installedDocument.reportPendingSource(
                EditorDocumentPendingSourceEvent.began, installationID: documentBindingInstallationID
            )
        }
    }

    func settleSourceSynchronizationPending() {
        guard isSourceSynchronizationPending else { return }
        isSourceSynchronizationPending = false
        if !hasPendingWriterLease {
            installedDocument.reportPendingSource(
                EditorDocumentPendingSourceEvent.synchronized, installationID: documentBindingInstallationID
            )
        }
        scheduleDeferredDocumentTransitionRetry()
    }

    private func withWriterAuthorizedTextMutation<Result>(in textView: STTextView, _ mutation: () -> Result) -> Result {
        let outermost = writerAuthorizedTextMutationDepth == 0
        if outermost { writerAuthorizedTextView = textView }
        writerAuthorizedTextMutationDepth += 1
        defer {
            writerAuthorizedTextMutationDepth -= 1
            if outermost { writerAuthorizedTextView = nil }
        }
        return mutation()
    }

    private func requestWriterActivation(
        in textView: STTextView,
        retryingAfterSynchronization: Bool = false
    ) -> Bool {
        guard let result = installedDocument.requestWriterActivation(
            installationID: documentBindingInstallationID
        ) else { return true }
        switch result {
        case let .activated(snapshot):
            installedDocument.synchronizeSourceSnapshot(snapshot)
            isNativeSourceSynchronized = true
            return true
        case let .synchronize(snapshot):
            let isExactBase = nativeTextMatches(textView, snapshot.source)
            if !isExactBase { applyReconciledSource(snapshot.source, replacing: "", in: textView) }
            installedDocument.synchronizeSourceSnapshot(snapshot)
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            scheduleDeferredDocumentTransitionRetry()
            guard isExactBase, !retryingAfterSynchronization else { return false }
            return requestWriterActivation(in: textView, retryingAfterSynchronization: true)
        case let .rejected(snapshot):
            if !nativeTextMatches(textView, snapshot.source) {
                applyReconciledSource(snapshot.source, replacing: "", in: textView)
            }
            installedDocument.synchronizeSourceSnapshot(snapshot)
            isNativeSourceSynchronized = true
            settleSourceSynchronizationPending()
            scheduleDeferredDocumentTransitionRetry()
            return false
        case .released, .releaseRejected:
            assertionFailure("Writer activation returned a release result")
            return false
        }
    }

    func textViewWillChangeText(_ notification: Notification) {
        guard !isUpdating else { return }
        if let textView = notification.object as? MarkdownSTTextView {
            textView.capturePotentialMarkedTextReplacementRange(textView.selectedRange())
        }
        isNativeSourceSynchronized = false
        isUserEditing = true
        scheduleUserEditingReset()
    }

    func textViewDidChangeText(_ notification: Notification) {
        guard !isUpdating, let textView = notification.object as? STTextView else { return }
        isUserEditing = true
        scheduleUserEditingReset()
        syncTextFromTextViewIfNeeded(textView)
        if let textView = textView as? MarkdownSTTextView {
            imageThumbnailPresentationController.documentTextDidChange(in: textView)
            textView.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
            scheduleDirectHighlight(in: textView)
        }
        reportVisibleRangeIfNeeded(in: textView)
        schedulePendingNavigationAfterInput(in: textView)
    }

    func textView(_ textView: STTextView, willChangeTextIn affectedCharRange: NSTextRange, replacementString: String) {
        guard let textView = textView as? MarkdownSTTextView else { return }
        let range = NSRange(affectedCharRange, in: textView.textContentManager)
        textView.lineIndexCache.textWillChange(in: range, replacementString: replacementString)
        guard !isUpdating else { return }
        textView.confirmPotentialMarkedTextReplacementRange(range)
    }

    func textView(
        _ textView: STTextView,
        shouldChangeTextIn affectedCharRange: NSTextRange,
        replacementString: String?
    ) -> Bool {
        guard !isUpdating else { return true }
        if editingBehaviorGuard.isApplying { return authorizeReentrantReplacement(in: textView) }
        let fileKind = commandProxy?.currentFileKind() ?? .markdown
        let selection = NSRange(affectedCharRange, in: textView.textContentManager)
        (textView as? MarkdownSTTextView)?.capturePotentialMarkedTextReplacementRange(selection)
        let shouldTriggerCompletion = replacementString.map {
            EditorCompletionSupport.shouldTriggerCompletion(
                replacementString: $0,
                emojiShortcodePrefixBeforeChange: EditorCompletionSupport.emojiShortcodePrefixBeforeSelection(
                    in: textView, selection: selection
                ),
                fileKind: fileKind
            )
        } ?? false
        let proposal = EditingBehaviorsSupport.proposedChange(
            in: textView, affectedRange: affectedCharRange, replacementString: replacementString,
            fileKind: fileKind, editingGuard: editingBehaviorGuard
        )
        return applyProposedChange(proposal, to: textView, triggerCompletion: shouldTriggerCompletion)
    }

    private func authorizeReentrantReplacement(in textView: STTextView) -> Bool {
        guard writerAuthorizedTextMutationDepth > 0, writerAuthorizedTextView === textView else {
            (textView as? MarkdownSTTextView)?.discardUnconfirmedMarkedTextReplacementRange()
            return false
        }
        isUserEditing = true
        scheduleUserEditingReset()
        return true
    }

    private func applyProposedChange(
        _ proposedBehavior: EditingBehaviorProposal, to textView: STTextView, triggerCompletion: Bool
    ) -> Bool {
        if case .selectionOnly = proposedBehavior {
            (textView as? MarkdownSTTextView)?.discardUnconfirmedMarkedTextReplacementRange()
            return EditingBehaviorsSupport.apply(proposedBehavior, to: textView, editingGuard: editingBehaviorGuard)
        }
        guard preflightTextMutation(in: textView, allowsPendingStalePublication: true) else {
            (textView as? MarkdownSTTextView)?.discardUnconfirmedMarkedTextReplacementRange()
            return false
        }
        isUserEditing = true
        scheduleUserEditingReset()
        let allowNative = applyPreflightedEditingBehavior(proposedBehavior, to: textView)
        if triggerCompletion { requestCompletion(afterApplyingChangeIn: textView) }
        if !allowNative { (textView as? MarkdownSTTextView)?.discardUnconfirmedMarkedTextReplacementRange() }
        return allowNative
    }

    func textView(_ textView: STTextView, didChangeTextIn _: NSTextRange, replacementString _: String) {
        guard !isUpdating else { return }
        isUserEditing = true
        scheduleUserEditingReset()
        syncTextFromTextViewIfNeeded(textView)
        if let textView = textView as? MarkdownSTTextView {
            imageThumbnailPresentationController.documentTextDidChange(in: textView)
            textView.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
            scheduleDirectHighlight(in: textView)
        }
        schedulePendingNavigationAfterInput(in: textView)
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !isUpdating, let textView = notification.object as? STTextView else { return }
        let didSync = syncTextFromTextViewIfNeeded(textView)
        if didSync {
            isUserEditing = true
            scheduleUserEditingReset()
            if let textView = textView as? MarkdownSTTextView {
                imageThumbnailPresentationController.documentTextDidChange(in: textView)
            }
        }
        if let textView = textView as? MarkdownSTTextView {
            textView.clearPotentialMarkedTextReplacementRangeIfUnmarked()
            scheduleMarkedTextReplacementRangeCleanup(for: textView)
            if didSync || highlightConfiguration?.developmentPresentation.enablesInlineFoldReveal == true {
                scheduleDirectHighlight(in: textView)
            }
        }
        publishObservedSelection(textView.selectedRange())
        scrollProxy?.emitVisibleLine(containingUTF16Offset: textView.selectedRange().location, in: textView)
        reportVisibleRangeIfNeeded(in: textView)
        schedulePendingNavigationAfterInput(in: textView)
    }
}

// MARK: - Commands, Completion, Paste, Drop & Bridges

@MainActor
extension MarkdownTextViewCoordinator {
    func attachScrollProxy(_ proxy: EditorScrollProxy?, to textView: STTextView) {
        if scrollProxy !== proxy {
            scrollProxy?.detach()
            scrollProxy = proxy
        }
        // Coordinator owns the single boundsDidChangeNotification scroll dispatcher.
        proxy?.attach(to: textView, observesBounds: false)
    }

    func detachScrollProxy() { scrollProxy?.detach(); scrollProxy = nil }

    func attachVisibleRangeReporter(_ handler: @escaping (NSRange) -> Void, to textView: STTextView) {
        visibleRangeChangeHandler = handler
        if visibleRangeTextView !== textView {
            visibleRangeObserver = nil
            visibleRangeTextView = textView
            lastVisibleTextRange = nil
            lastCacheTrimSelection = nil
            if let clipView = textView.enclosingScrollView?.contentView {
                clipView.postsBoundsChangedNotifications = true
                visibleRangeObserver = NotificationToken(NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification, object: clipView, queue: .main
                ) { [weak self, weak textView] _ in
                    Task { @MainActor [weak self, weak textView] in
                        guard let textView else { return }
                        self?.reportVisibleRangeIfNeeded(in: textView)
                    }
                })
            }
        }
        reportVisibleRangeIfNeeded(in: textView)
    }

    func detachVisibleRangeReporter() {
        textElementCacheTrimmer.cancel()
        visibleRangeObserver = nil
        visibleRangeTextView = nil
        visibleRangeChangeHandler = nil
        lastVisibleTextRange = nil
        lastCacheTrimSelection = nil
    }

    func attachCommandProxy(_ proxy: EditorCommandProxy?, to textView: STTextView) {
        if commandProxy !== proxy { commandProxy?.detach(from: textView); commandProxy = proxy }
        proxy?.attach(to: textView, fileKind: proxy?.currentFileKind() ?? .markdown) { [weak self, weak textView] cmd in
            guard let self, let textView else { return }
            performCommand(cmd, in: textView)
        }
    }

    func detachCommandProxy(from textView: STTextView) { commandProxy?.detach(from: textView); commandProxy = nil }
    func updateCompletionWorkspace(_ workspace: CompletionWorkspace) { completionWorkspace = workspace }
    func updateImageAssetInserter(_ inserter: EditorImageAssetInserter?) { imageAssetInserter = inserter }

    func updateImageAssetContextID(_ contextID: String?) {
        if !imageAssetContextIDMatches(contextID) { imageAssetInsertionGeneration &+= 1 }
        imageAssetContextID = contextID
    }

    func imageAssetContextIDMatches(_ contextID: String?) -> Bool {
        switch (imageAssetContextID, contextID) {
        case (nil, nil): true
        case let (current?, candidate?): ExactSourceText.matches(current, candidate)
        default: false
        }
    }

    func reportVisibleRangeIfNeeded(in textView: STTextView) {
        guard let visibleRange = MarkdownTextView.visibleTextRange(of: textView) else { return }
        let viewportChanged = visibleRange != lastVisibleTextRange
        if viewportChanged {
            lastVisibleTextRange = visibleRange
            scrollProxy?.emitVisibleLine(
                containingUTF16Offset: EditorVisibleTop.utf16Offset(in: textView) ?? visibleRange.location, in: textView
            )
            visibleRangeChangeHandler?(visibleRange)
            if let textView = textView as? MarkdownSTTextView {
                noteVisibleRangeForDirectHighlight(visibleRange, in: textView)
            }
            refreshFindMatchHighlightAfterViewportChange(in: textView)
        }
        let selection = textView.selectedRange()
        guard viewportChanged || selection != lastCacheTrimSelection else { return }
        lastCacheTrimSelection = selection
        textElementCacheTrimmer.visibleRangeDidChange(visibleRange, in: textView) { [weak self] in
            guard let self else { return false }
            return !isUpdating && !hasPendingWriterLease
        }
    }

    func attachPasteAndDragHandlers(to textView: MarkdownSTTextView) {
        textView.pasteHandler = { [weak self, weak textView] _, pasteboard in
            guard let self, let textView else { return false }
            return handlePaste(in: textView, pasteboard: pasteboard)
        }
        textView.imageFileDropHandler = imageAssetInserter == nil ? nil : { [weak self, weak textView] _, urls in
            guard let self, let textView else { return false }
            return handleImageFileDrop(in: textView, urls: urls)
        }
    }

    func detachPasteAndDragHandlers(from textView: MarkdownSTTextView) {
        textView.pasteHandler = nil
        textView.imageFileDropHandler = nil
    }

    func cancelCompletionRequest() { completionRequestID += 1; completionTask?.cancel(); completionTask = nil }

    func performCommand(_ command: MarkdownEditCommand, in textView: STTextView) {
        guard let proposal = EditingBehaviorsSupport.proposedCommand(
            command, in: textView, editingGuard: editingBehaviorGuard,
            fileKind: commandProxy?.currentFileKind() ?? .markdown
        ) else {
            if EditingBehaviorsSupport.isMathCommand(command), !editingBehaviorGuard.isApplying, !textView.hasMarkedText() {
                NSSound.beep()
            }
            return
        }
        switch proposal {
        case .allowNativeInput: return
        case .selectionOnly:
            _ = EditingBehaviorsSupport.apply(proposal, to: textView, editingGuard: editingBehaviorGuard)
        case .textMutation:
            performPreflightedTextMutation(in: textView) {
                _ = EditingBehaviorsSupport.apply(proposal, to: textView, editingGuard: editingBehaviorGuard)
            }
        }
    }

    func textView(_ textView: STTextView, completionItemsAtLocation _: any NSTextLocation) async -> [any STCompletionItem]? {
        guard !textView.hasMarkedText() else { return nil }
        let text = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        let cursor = textView.selectedRange().location
        var workspace = completionWorkspace
        workspace.recentlyUsedCompletionIDs = recentCompletionIDs
        completionRequestID += 1
        let requestID = completionRequestID
        completionTask?.cancel()
        let task = Task.detached(priority: .userInitiated) {
            CompletionEngine().complete(text: text, cursor: cursor, workspace: workspace)
        }
        completionTask = task
        let completions = await task.value
        if completionRequestID == requestID { completionTask = nil }
        guard !task.isCancelled, completionRequestID == requestID, !completions.isEmpty else { return nil }
        return completions.map { MarkdownCompletionItem(completion: $0) }
    }

    func textView(_ textView: STTextView, insertCompletionItem item: any STCompletionItem) {
        guard let item = item as? MarkdownCompletionItem else { return }
        guard performPreflightedTextMutation(in: textView, {
            EditorCompletionSupport.insert(item.completion, into: textView, editingGuard: editingBehaviorGuard)
        }) else { return }
        recentCompletionIDs = EditorCompletionSupport.recentCompletionIDs(selecting: item.id, existing: recentCompletionIDs)
    }

    func requestCompletion(afterApplyingChangeIn textView: STTextView) {
        Task { @MainActor [weak textView] in
            await Task.yield()
            guard let textView, !textView.hasMarkedText() else { return }
            textView.complete(nil)
        }
    }

    func updateImageThumbnailPresentationConfiguration(
        _ configuration: EditorImageThumbnailConfiguration?,
        documentIdentity: EditorDocumentIdentity?,
        isPresentationEnabled: Bool,
        in textView: MarkdownSTTextView
    ) {
        imageThumbnailPresentationController.updateConfiguration(
            configuration, documentIdentity: documentIdentity,
            isPresentationEnabled: isPresentationEnabled, in: textView
        )
    }

    func applyImageThumbnailPresentation(
        foldPlan: WYSIWYGFoldPlan?, in textView: MarkdownSTTextView, forceReapply: Bool
    ) {
        guard let source = MarkdownTextView.textStorage(of: textView)?.string else { return }
        imageThumbnailPresentationController.apply(
            foldPlan: foldPlan, source: source, selection: textView.selectedRange(),
            forceReapply: forceReapply, in: textView
        )
    }

    func detachImageThumbnailPresentation(from textView: MarkdownSTTextView) {
        imageThumbnailPresentationController.detach(from: textView)
    }
}

private extension MarkdownTextViewCoordinator {
    func handlePaste(in textView: MarkdownSTTextView, pasteboard: NSPasteboard) -> Bool {
        guard MarkdownEditing.shouldHandleBehavior(hasMarkedText: textView.hasMarkedText()) else { return false }
        if applyURLSmartPaste(in: textView, pasteboard: pasteboard) { return true }
        guard imageAssetInserter != nil else { return false }
        let assets = MarkdownSTTextView.imageAssets(from: pasteboard)
        guard !assets.isEmpty else { return false }
        insertImageAssets(assets, into: textView, replacementRange: textView.selectedRange())
        return true
    }

    func applyURLSmartPaste(in textView: MarkdownSTTextView, pasteboard: NSPasteboard) -> Bool {
        guard let url = pasteboard.string(forType: .string), SmartPaste.isSingleURL(url) else { return false }
        let storage = MarkdownTextView.textStorage(of: textView)?.mutableString
        let length = storage?.length ?? ((textView.text ?? "") as NSString).length
        let range = textView.selectedRange().clamped(toLength: length)
        guard range.length > 0 else { return false }
        let selected = storage?.substring(with: range) ?? ((textView.text ?? "") as NSString).substring(with: range)
        guard let replacement = SmartPaste.linkReplacement(selection: selected, url: url) else { return false }
        let nextSel = NSRange(location: range.location + (replacement as NSString).length, length: 0)
        performPreflightedTextMutation(in: textView) {
            EditingBehaviorsSupport.applyReplacement(
                replacement, replacementRange: range, newSelection: nextSel, to: textView, editingGuard: editingBehaviorGuard
            )
        }
        return true
    }

    func handleImageFileDrop(in textView: MarkdownSTTextView, urls: [URL]) -> Bool {
        guard imageAssetInserter != nil,
              MarkdownEditing.shouldHandleBehavior(hasMarkedText: textView.hasMarkedText()),
              !urls.isEmpty
        else { return false }
        insertImageAssets(urls.map(EditorImageAsset.file), into: textView, replacementRange: textView.selectedRange())
        return true
    }

    func insertImageAssets(_ assets: [EditorImageAsset], into textView: MarkdownSTTextView, replacementRange: NSRange) {
        guard let imageAssetInserter, beginAsynchronousTextMutationLease(in: textView) else { return }
        let capturedText = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        let context = EditorImageAssetInsertionContext(
            text: capturedText,
            replacementRange: replacementRange.clamped(toLength: (capturedText as NSString).length),
            imageAssetContextID: imageAssetContextID,
            generation: imageAssetInsertionGeneration,
            requiresPublicationProof: installedDocument.hasSourceContract
        )
        Task { @MainActor [self, weak textView] in
            var leaseActive = true
            defer { if leaseActive { endAsynchronousTextMutationLease() } }
            guard let textView else { return }
            let transaction = await imageAssetInserter(assets)
            guard canCommitImageAssetInsertion(transaction, in: textView, context: context) else {
                endAsynchronousTextMutationLease(); leaseActive = false; await transaction.discard(); return
            }
            let valid = await transaction.validateBeforeCommit()
            guard valid, canCommitImageAssetInsertion(transaction, in: textView, context: context) else {
                endAsynchronousTextMutationLease(); leaseActive = false; await transaction.discard(); return
            }
            endAsynchronousTextMutationLease(); leaseActive = false
            guard commitImageAssetInsertion(transaction, in: textView, context: context) else {
                await transaction.discard(); return
            }
            transaction.commit()
        }
    }

    func canCommitImageAssetInsertion(
        _ transaction: EditorImageAssetInsertion, in textView: MarkdownSTTextView, context: EditorImageAssetInsertionContext
    ) -> Bool {
        guard !transaction.replacement.isEmpty,
              imageAssetInsertionGeneration == context.generation,
              imageAssetContextIDMatches(context.imageAssetContextID),
              !context.requiresPublicationProof || installedDocument.hasSourceContract,
              MarkdownEditing.shouldHandleBehavior(hasMarkedText: textView.hasMarkedText())
        else { return false }
        let current = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        guard ExactSourceText.matches(current, context.text) else { transaction.onDocumentChanged(); return false }
        return true
    }

    func commitImageAssetInsertion(
        _ transaction: EditorImageAssetInsertion, in textView: MarkdownSTTextView, context: EditorImageAssetInsertionContext
    ) -> Bool {
        guard canCommitImageAssetInsertion(transaction, in: textView, context: context) else { return false }
        let insertion = transaction.replacement
        let current = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        let range = context.replacementRange.clamped(toLength: (current as NSString).length)
        let nextSel = NSRange(location: range.location + (insertion as NSString).length, length: 0)
        let expected = (current as NSString).replacingCharacters(in: range, with: insertion)
        guard performPreflightedTextMutation(in: textView, {
            EditingBehaviorsSupport.applyReplacement(
                insertion, replacementRange: range, newSelection: nextSel, to: textView, editingGuard: editingBehaviorGuard
            )
        }) else { return false }
        let final = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        guard ExactSourceText.matches(final, expected) else { return false }
        guard context.requiresPublicationProof else { return true }
        guard let snapshot = currentInstalledSourceSnapshot else { return false }
        return ExactSourceText.matches(snapshot.source, expected) && installedDocument.isSourceRevisionCurrent()
    }
}

private struct EditorImageAssetInsertionContext {
    let text: String
    let replacementRange: NSRange
    let imageAssetContextID: String?
    let generation: UInt64
    let requiresPublicationProof: Bool
}
