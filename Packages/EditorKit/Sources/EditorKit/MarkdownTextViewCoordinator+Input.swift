import AppKit
import MarkdownCore
import STTextView

// MARK: - Commands, Completion, Paste, Drop & Bridges

@MainActor
extension MarkdownTextViewCoordinator {
    func attachScrollProxy(_ proxy: EditorScrollProxy?, to textView: STTextView) {
        if scrollProxy !== proxy { scrollProxy?.detach(); scrollProxy = proxy }
        proxy?.attach(to: textView, observesBounds: false)
    }

    func attachVisibleRangeReporter(_ handler: @escaping (NSRange) -> Void, to textView: STTextView) {
        visibleRangeChangeHandler = handler
        if visibleRangeTextView !== textView {
            visibleRangeObserver = nil; visibleRangeTextView = textView
            lastVisibleTextRange = nil; lastCacheTrimSelection = nil
            if let clip = textView.enclosingScrollView?.contentView {
                clip.postsBoundsChangedNotifications = true
                visibleRangeObserver = NotificationToken(NotificationCenter.default.addObserver(
                    forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
                ) { [weak self, weak textView] _ in
                    Task { @MainActor [weak self, weak textView] in
                        if let textView { self?.reportVisibleRangeIfNeeded(in: textView) }
                    }
                })
            }
        }
        reportVisibleRangeIfNeeded(in: textView)
    }

    func detachVisibleRangeReporter() {
        textElementCacheTrimmer.cancel(); visibleRangeObserver = nil; visibleRangeTextView = nil
        visibleRangeChangeHandler = nil; lastVisibleTextRange = nil; lastCacheTrimSelection = nil
    }

    func attachCommandProxy(_ proxy: EditorCommandProxy?, to textView: STTextView) {
        if commandProxy !== proxy { commandProxy?.detach(from: textView); commandProxy = proxy }
        proxy?.attach(to: textView, fileKind: proxy?.fileKind ?? .markdown) { [weak self, weak textView] cmd in
            if let self, let textView { performCommand(cmd, in: textView) }
        }
    }

    func updateCompletionWorkspace(_ workspace: CompletionWorkspace) {
        completionWorkspace = workspace
    }

    func updateImageAssetInserter(_ inserter: EditorImageAssetInserter?) {
        imageAssetInserter = inserter
    }

    func updateImageAssetContextID(_ contextID: String?) {
        if !imageAssetContextIDMatches(contextID) { imageAssetInsertionGeneration &+= 1 }
        imageAssetContextID = contextID
    }

    private func imageAssetContextIDMatches(_ contextID: String?) -> Bool {
        switch (imageAssetContextID, contextID) {
        case (nil, nil): true
        case let (cur?, cand?): ExactSourceText.matches(cur, cand)
        default: false
        }
    }

    func reportVisibleRangeIfNeeded(in textView: STTextView) {
        guard let vis = MarkdownTextView.visibleTextRange(of: textView) else { return }
        let changed = vis != lastVisibleTextRange
        if changed {
            lastVisibleTextRange = vis
            let topOffset = EditorVisibleTop.utf16Offset(in: textView) ?? vis.location
            scrollProxy?.emitVisibleLine(containingUTF16Offset: topOffset, in: textView)
            visibleRangeChangeHandler?(vis)
            if let tv = textView as? MarkdownSTTextView, highlightConfiguration != nil, highlightViewport.update(vis) {
                scheduleDirectHighlight(in: tv)
            }
            refreshFindMatchHighlightAfterViewportChange(in: textView)
        }
        let sel = textView.selectedRange()
        guard changed || sel != lastCacheTrimSelection else { return }
        lastCacheTrimSelection = sel
        textElementCacheTrimmer.visibleRangeDidChange(vis, in: textView) { [weak self] in
            self.map { !$0.isUpdating && !$0.hasPendingWriterLease } ?? false
        }
    }

    func attachPasteAndDragHandlers(to textView: MarkdownSTTextView) {
        textView.pasteHandler = { [weak self, weak textView] _, pb in
            self.flatMap { coord in textView.map { coord.handlePaste(in: $0, pasteboard: pb) } } ?? false
        }
        textView.imageFileDropHandler = imageAssetInserter == nil ? nil : { [weak self, weak textView] _, urls in
            guard let self, let tv = textView, imageAssetInserter != nil, !urls.isEmpty,
                  MarkdownEditing.shouldHandleBehavior(hasMarkedText: tv.hasMarkedText()) else { return false }
            insertImageAssets(urls.map(EditorImageAsset.file), into: tv, replacementRange: tv.selectedRange())
            return true
        }
    }

    func detachPasteAndDragHandlers(from textView: MarkdownSTTextView) {
        textView.pasteHandler = nil; textView.imageFileDropHandler = nil
    }

    func performCommand(_ command: MarkdownEditCommand, in textView: STTextView) {
        let kind = commandProxy?.fileKind ?? .markdown
        guard let prop = EditingBehaviorsSupport.proposedCommand(
            command, in: textView, editingGuard: editingBehaviorGuard, fileKind: kind
        ) else {
            if EditingBehaviorsSupport.isMathCommand(command), !editingBehaviorGuard.isApplying,
               !textView.hasMarkedText() { NSSound.beep() }
            return
        }
        let run = { _ = EditingBehaviorsSupport.apply(prop, to: textView, editingGuard: self.editingBehaviorGuard) }
        switch prop {
        case .allowNativeInput: return
        case .selectionOnly: run()
        case .textMutation: performPreflightedTextMutation(in: textView, run)
        }
    }

    func textView(
        _ textView: STTextView, completionItemsAtLocation _: any NSTextLocation
    ) async -> [any STCompletionItem]? {
        guard !textView.hasMarkedText() else { return nil }
        let src = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        let cursor = textView.selectedRange().location
        var ws = completionWorkspace; ws.recentlyUsedCompletionIDs = recentCompletionIDs
        completionRequestID += 1; let reqID = completionRequestID; completionTask?.cancel()
        let task = Task.detached(priority: .userInitiated) {
            CompletionEngine().complete(text: src, cursor: cursor, workspace: ws)
        }
        completionTask = task; let items = await task.value
        if completionRequestID == reqID { completionTask = nil }
        guard !task.isCancelled, completionRequestID == reqID, !items.isEmpty else { return nil }
        return items.map(MarkdownCompletionItem.init)
    }

    func textView(_ textView: STTextView, insertCompletionItem item: any STCompletionItem) {
        guard let item = item as? MarkdownCompletionItem, performPreflightedTextMutation(in: textView, {
            EditorCompletionSupport.insert(item.completion, into: textView, editingGuard: editingBehaviorGuard)
        }) else { return }
        recentCompletionIDs = EditorCompletionSupport.recentCompletionIDs(
            selecting: item.id,
            existing: recentCompletionIDs
        )
    }

    func updateImageThumbnailPresentationConfiguration(
        _ configuration: EditorImageThumbnailConfiguration?, documentIdentity: EditorDocumentIdentity?,
        isPresentationEnabled: Bool, in textView: MarkdownSTTextView
    ) {
        imageThumbnailPresentationController.updateConfiguration(
            configuration, documentIdentity: documentIdentity, isPresentationEnabled: isPresentationEnabled,
            in: textView
        )
    }

    func applyImageThumbnailPresentation(
        foldPlan: WYSIWYGFoldPlan?, in textView: MarkdownSTTextView, forceReapply: Bool
    ) {
        guard let src = MarkdownTextView.textStorage(of: textView)?.string else { return }
        imageThumbnailPresentationController.apply(
            foldPlan: foldPlan, source: src, selection: textView.selectedRange(), forceReapply: forceReapply,
            in: textView
        )
    }

    func detachImageThumbnailPresentation(from textView: MarkdownSTTextView) {
        imageThumbnailPresentationController.detach(from: textView)
    }

    private func handlePaste(in textView: MarkdownSTTextView, pasteboard: NSPasteboard) -> Bool {
        guard MarkdownEditing.shouldHandleBehavior(hasMarkedText: textView.hasMarkedText()) else { return false }
        if applyURLSmartPaste(in: textView, pasteboard: pasteboard) { return true }
        guard imageAssetInserter != nil else { return false }
        let assets = MarkdownSTTextView.imageAssets(from: pasteboard)
        guard !assets.isEmpty else { return false }
        insertImageAssets(assets, into: textView, replacementRange: textView.selectedRange()); return true
    }

    private func applyURLSmartPaste(in textView: MarkdownSTTextView, pasteboard: NSPasteboard) -> Bool {
        guard let url = pasteboard.string(forType: .string), SmartPaste.isSingleURL(url) else { return false }
        let storage = MarkdownTextView.textStorage(of: textView)?.mutableString
        let fallback = (textView.text ?? "") as NSString, len = storage?.length ?? fallback.length
        let range = textView.selectedRange().clamped(toLength: len)
        guard range.length > 0 else { return false }
        let selected = storage?.substring(with: range) ?? fallback.substring(with: range)
        guard let rep = SmartPaste.linkReplacement(selection: selected, url: url) else { return false }
        let nextSel = NSRange(range.location + (rep as NSString).length, 0)
        performPreflightedTextMutation(in: textView) {
            EditingBehaviorsSupport.applyReplacement(
                rep, replacementRange: range, newSelection: nextSel, to: textView, editingGuard: editingBehaviorGuard
            )
        }
        return true
    }

    private func insertImageAssets(
        _ assets: [EditorImageAsset], into textView: MarkdownSTTextView, replacementRange: NSRange
    ) {
        guard let inserter = imageAssetInserter, !isUpdating, !isSourceSynchronizationPending,
              preflightTextMutation(in: textView) else { return }
        let wasPending = hasPendingWriterLease; asynchronousTextMutationLeaseCount += 1
        if !wasPending { reportPending(EditorDocumentPendingSourceEvent.began) }
        let captured = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        let repRange = replacementRange.clamped(toLength: (captured as NSString).length)
        let ctxID = imageAssetContextID, gen = imageAssetInsertionGeneration
        let needsProof = documentBinding?.sourceContract != nil
        let canCommit: (EditorImageAssetInsertion, MarkdownSTTextView) -> Bool = { tx, tv in
            guard !tx.replacement.isEmpty, self.imageAssetInsertionGeneration == gen,
                  self.imageAssetContextIDMatches(ctxID), !needsProof || self.documentBinding?.sourceContract != nil,
                  MarkdownEditing.shouldHandleBehavior(hasMarkedText: tv.hasMarkedText()) else { return false }
            let cur = MarkdownTextView.textStorage(of: tv)?.string ?? tv.text ?? ""
            guard ExactSourceText.matches(cur, captured) else { tx.onDocumentChanged(); return false }
            return true
        }
        Task { @MainActor [self, weak textView] in
            var leaseActive = true
            let endLease = {
                guard leaseActive else { return }
                leaseActive = false
                if self.asynchronousTextMutationLeaseCount > 0 { self.asynchronousTextMutationLeaseCount -= 1 }
                if !self.hasPendingWriterLease {
                    self.reportPending(EditorDocumentPendingSourceEvent.synchronized)
                    self.scheduleDeferredDocumentTransitionRetry()
                }
            }
            defer { endLease() }
            guard let textView else { return }
            let tx = await inserter(assets)
            guard canCommit(tx, textView), await tx.validateBeforeCommit(), canCommit(tx, textView)
            else { endLease(); await tx.discard(); return }
            endLease()
            guard commitImageAssetInsertion(tx, in: textView, replacementRange: repRange, needsProof: needsProof)
            else { await tx.discard(); return }
            tx.commit()
        }
    }

    private func commitImageAssetInsertion(
        _ tx: EditorImageAssetInsertion, in textView: MarkdownSTTextView,
        replacementRange: NSRange, needsProof: Bool
    ) -> Bool {
        let ins = tx.replacement, cur = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        let range = replacementRange.clamped(toLength: (cur as NSString).length)
        let nextSel = NSRange(range.location + (ins as NSString).length, 0)
        let expected = (cur as NSString).replacingCharacters(in: range, with: ins)
        guard performPreflightedTextMutation(in: textView, {
            EditingBehaviorsSupport.applyReplacement(
                ins, replacementRange: range, newSelection: nextSel, to: textView, editingGuard: editingBehaviorGuard
            )
        }) else { return false }
        let live = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
        guard ExactSourceText.matches(live, expected) else { return false }
        guard needsProof else { return true }
        guard let snap = currentInstalledSourceSnapshot else { return false }
        return ExactSourceText.matches(snap.source, expected) && isSourceRevisionCurrent()
    }
}
