import AppKit
import MarkdownCore
import STTextView
import SwiftUI

@MainActor
final class MarkdownTextViewCoordinator: @preconcurrency STTextViewDelegate {
    let documentBindingInstallationID = EditorDocumentBindingInstallationID()
    var textBinding: Binding<String>, selectionBinding: Binding<NSRange?>
    var documentBinding: EditorDocumentBindingRegistration?
    var currentInstalledSourceSnapshot: EditorDocumentSourceSnapshot?
    var currentDocumentIdentity: EditorDocumentIdentity?, isDocumentInstalled = false
    var nextCandidateGeneration: UInt64 = 0
    var preparedDocumentTransitionGeneration, installedCandidateGeneration: UInt64?
    var preparedNativeSourceGeneration: UInt64?, deferredCandidate: EditorDocumentTransitionCandidate?
    weak var deferredTextView, liveTextView: MarkdownSTTextView?
    var deferredRetryTask: Task<Void, Never>?, deferredInstallationHandler: EditorDeferredInstallationHandler?

    var publishesSelectionBinding = true, isUpdating = false, isUserEditing = false
    var lastNativeEdit: (binding: EditorDocumentBindingID, revision: Int)?
    var isChangingNativeText = false
    /// shouldChangeText already asked for the writer on behalf of the next native edit.
    var isNextNativeEditPreflighted = false
    var sourceHistoryObserver: NotificationToken?, multiRangeUndo: UndoManager?, pendingDeletionOffsets = IndexSet()
    /// A pasteboard read may succeed even when App rolls back the resulting edit.
    var sourceRejectionGeneration: UInt64 = 0, guardedReplacementBase: EditorDocumentSourceSnapshot?
    var text: String {
        get { textBinding.wrappedValue } set { textBinding.wrappedValue = newValue }
    }

    var selection: NSRange? {
        get { selectionBinding.wrappedValue } set { selectionBinding.wrappedValue = newValue }
    }

    var isPreparedDocumentInstalled: Bool {
        isDocumentInstalled && preparedDocumentTransitionGeneration == installedCandidateGeneration
    }

    var lastAppliedHighlightRevision, minimumReconciledHighlightRevision: Int?
    var invalidateReconciledPresentation: (() -> Int)?, lastAppliedHighlightFoldPlan: WYSIWYGFoldPlan?
    var reconciledSourcePresentationGeneration: UInt64 = 0, hasDeferredReconciliationPresentation = false

    // Direct off-main highlight pipeline (avoids SwiftUI @State rebuilds on keystrokes/scrolls).
    var highlightConfiguration: EditorHighlightConfiguration?
    private var lastHighlightDocumentIdentity: EditorDocumentIdentity?, highlightRevision = 0
    private let highlightScheduler = EditorHighlightScheduler()
    let highlightViewport = EditorHighlightViewport()
    private var userEditingResetGeneration: UInt64 = 0, userEditingResetTask: Task<Void, Never>?

    /// Find-match decoration currently on the storage, so an unchanged request costs nothing.
    /// The highlight pass preserves decoration, so re-application is needed only on change.
    var appliedFindMatchHighlight: EditorFindMatchHighlightRequest?
    /// Document the applied decoration belongs to.
    ///
    /// This must not be reset per update. `finishDocumentTransition` runs on *every*
    /// representable update, so forgetting there made `applied` and an incoming `nil` request
    /// compare equal and skipped the storage clear — closing the find bar left its highlight
    /// behind. Only a genuine identity change may forget.
    var appliedFindHighlightDocument: EditorDocumentIdentity?
    var appliedFindMatchHighlightSpan, appliedFindMatchHighlightMaterialisation: NSRange?
    weak var findHighlightStorage: NSTextStorage?
    var findHighlightEditObserver: NotificationToken?

    var navigationState = EditorNavigationStateMachine()
    var navigationRetryTask, navigationInputDeferralTask: Task<Void, Never>?
    var isApplyingNavigation = false
    private(set) var lastHandledFocusRequestID, pendingFocusRequestID: Int?
    private weak var pendingFocusTextView: STTextView?
    private var focusRetryTask: Task<Void, Never>?

    var scrollProxy: EditorScrollProxy?, commandProxy: EditorCommandProxy?
    let editingBehaviorGuard = EditingBehaviorGuard()
    var writerAuthorizedTextMutationDepth = 0
    weak var writerAuthorizedTextView: STTextView?
    var completionWorkspace: CompletionWorkspace = .empty
    var imageAssetInserter: EditorImageAssetInserter?, imageAssetContextID: String?
    var imageAssetInsertionGeneration: UInt64 = 0
    let imageThumbnailPresentationController = WYSIWYGImagePresentationController()
    var recentCompletionIDs: [String] = [], proposedCompletion: ProposedCompletionEdit?
    weak var completionAfterEdit: STTextView?
    var completionTriggerTask: Task<Void, Never>?, completionRequest: EditorCompletionRequest?
    var completionTask: Task<[Completion], Never>?

    weak var visibleRangeTextView: STTextView?
    var visibleRangeObserver: NotificationToken?, visibleRangeChangeHandler: ((NSRange) -> Void)?
    var lastVisibleTextRange, lastCacheTrimSelection: NSRange?
    let textElementCacheTrimmer = EditorTextElementCacheTrimmer()
    var markedTextCleanupTask: Task<Void, Never>?
    var representableUpdateDepth = 0, selectionPublicationGeneration: UInt64 = 0
    var isSourceSynchronizationPending = false, asynchronousTextMutationLeaseCount = 0
    var isNativeSourceSynchronized = true
    let nativeSourceCache = EditorNativeSourceCache()
    /// Format ▸ Line Breaks: the confirmation sheet, replaceable in tests.
    var lineBreakConversionPresenter: any EditorLineBreakConversionPresenting =
        EditorLineBreakConversionAlertPresenter()
    var isLineBreakConversionSheetOpen = false
    var hasPendingWriterLease: Bool {
        isSourceSynchronizationPending || asynchronousTextMutationLeaseCount > 0 || multiRangeUndo != nil
    }

    /// The exact binding/coordinator pair this editor installed, as App registered it.
    var currentDocumentBindingInstallation: EditorDocumentBindingInstallation? {
        documentBinding.map { .init(bindingID: $0.id, installationID: documentBindingInstallationID) }
    }

    init(text: Binding<String>, selection: Binding<NSRange?>) {
        textBinding = text
        selectionBinding = selection
    }

    func teardown(textView: MarkdownSTTextView) {
        highlightScheduler.cancel()
        userEditingResetTask?.cancel()
        userEditingResetTask = nil
        markedTextCleanupTask?.cancel()
        markedTextCleanupTask = nil
        findHighlightEditObserver = nil
        findHighlightStorage = nil
        textView.windowAttachmentHandler = nil
        if pendingFocusTextView === textView { cancelPendingFocusRequest() }
        detachPasteAndDragHandlers(from: textView)
        detachCommandProxy(from: textView)
        scrollProxy?.detach()
        scrollProxy = nil
        detachVisibleRangeReporter()
        cancelPendingNavigationTasks()
        invalidateDeferredSelectionPublication()
        cancelDeferredTransition()
        deferredInstallationHandler = nil
        invalidateReconciledPresentation = nil
        reconciledSourcePresentationGeneration &+= 1
        hasDeferredReconciliationPresentation = false
        minimumReconciledHighlightRevision = nil
        revokeInstalledDocumentBinding(in: textView)
        detachImageThumbnailPresentation(from: textView)
        textView.textDelegate = nil
        liveTextView = nil
    }

    func configureDirectHighlighting(
        _ configuration: EditorHighlightConfiguration?, documentIdentity: EditorDocumentIdentity?,
        didAssignWholeSource: Bool, in textView: MarkdownSTTextView
    ) {
        guard let configuration else {
            highlightConfiguration = nil
            highlightScheduler.cancel()
            return
        }
        let changed = highlightConfiguration != configuration || lastHighlightDocumentIdentity != documentIdentity
            || didAssignWholeSource || highlightRevision == 0
        highlightConfiguration = configuration
        lastHighlightDocumentIdentity = documentIdentity
        highlightScheduler.activate()
        if changed { scheduleDirectHighlight(in: textView) }
    }

    @discardableResult
    func scheduleDirectHighlight(in textView: MarkdownSTTextView) -> Int? {
        guard let config = highlightConfiguration else { return nil }
        highlightViewport.beginRequest(selection: textView.selectedRange())
        highlightRevision += 1
        let rev = highlightRevision
        highlightScheduler.restart(revision: rev) { [weak self, weak textView] scheduled in
            guard let self, let textView else { return }
            await applyDirectHighlight(for: scheduled, configuration: config, in: textView)
        }
        return rev
    }

    func scheduleUserEditingReset() {
        userEditingResetGeneration &+= 1
        let gen = userEditingResetGeneration
        guard userEditingResetTask == nil else { return }
        userEditingResetTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            userEditingResetTask = nil
            if userEditingResetGeneration == gen { isUserEditing = false } else { scheduleUserEditingReset() }
        }
    }

    private func applyDirectHighlight(
        for revision: Int, configuration: EditorHighlightConfiguration, in textView: MarkdownSTTextView
    ) async {
        guard MarkdownEditorView.shouldApplyScheduledHighlight(
            revision: revision, currentRevision: highlightRevision, taskIsCancelled: Task.isCancelled
        ), let storage = MarkdownTextView.textStorage(of: textView) else { return }
        let source = nativeSourceCache.copy(from: storage) ?? storage.string
        let sel = textView.selectedRange()
        let reqRange = highlightViewport.requestedRange ?? MarkdownEditorView.highlightRequestRange(
            visibleRange: highlightViewport.visibleRange, selection: sel
        )
        let res = await MarkdownEditorView.highlightService.highlight(
            source, fileKind: configuration.fileKind, visibleRange: reqRange, theme: configuration.editorTheme,
            customTheme: configuration.customTheme, fontName: configuration.fontName, fontSize: configuration.fontSize,
            developmentPresentation: configuration.developmentPresentation, selection: sel
        )
        guard MarkdownEditorView.shouldApplyScheduledHighlight(
            revision: revision, currentRevision: highlightRevision, taskIsCancelled: Task.isCancelled
        ), canApplyHighlightRevision(revision), !isUserEditing, !textView.hasMarkedText() else { return }
        highlightViewport.didComplete(range: res.range)
        isUpdating = true
        let didApply = MarkdownTextView.applyHighlightedText(
            HighlightedText(revision: revision, result: res), to: textView,
            previousFoldPlan: lastAppliedHighlightFoldPlan
        )
        if didApply {
            lastAppliedHighlightRevision = revision
            lastAppliedHighlightFoldPlan = res.foldPlan
        }
        isUpdating = false
        if didApply { applyImageThumbnailPresentation(foldPlan: res.foldPlan, in: textView, forceReapply: false) }
    }

    /// Re-materialises the applied request once a scroll leaves the decorated window.
    ///
    /// A viewport change does not reach `updateNSView` by itself, so without this the
    /// scroll would show matches without decoration.
    func refreshFindMatchHighlightAfterViewportChange(in textView: STTextView) {
        guard !isUpdating, !hasPendingWriterLease, !textView.hasMarkedText(),
              let req = appliedFindMatchHighlight, let vis = lastVisibleTextRange,
              let applied = appliedFindMatchHighlightMaterialisation,
              !EditorFindMatchHighlight.range(applied, contains: vis),
              let storage = MarkdownTextView.textStorage(of: textView) else { return }
        let prev = EditorFindMatchHighlight.PreviousHighlightState(
            request: req, decoratedSpan: appliedFindMatchHighlightSpan, materialisation: applied
        )
        appliedFindMatchHighlightSpan = EditorFindMatchHighlight.apply(
            req, previous: prev, visibleRange: vis, to: storage
        )
        appliedFindMatchHighlightMaterialisation = EditorFindMatchHighlight.materialisationRange(
            for: vis, storageLength: storage.length
        )
        textView.needsDisplay = true
    }

    /// Keeps the bounded clear span in the text storage's coordinate space as edits move marker
    /// attributes. Without this, a large insertion before a decorated match shifts the marker but
    /// leaves the recorded `NSRange` behind, so closing find can permanently strand decoration.
    func trackFindHighlightEdits(in textStorage: NSTextStorage) {
        guard findHighlightStorage !== textStorage else { return }
        findHighlightEditObserver = nil
        findHighlightStorage = textStorage
        findHighlightEditObserver = NotificationToken(NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification, object: textStorage, queue: .main
        ) { [weak self] note in
            guard let storage = note.object as? NSTextStorage,
                  storage.editedMask.contains(.editedCharacters) else { return }
            let ed = storage.editedRange, delta = storage.changeInLength, len = storage.length
            MainActor.assumeIsolated {
                self?.shiftFindHighlights(afterEditing: ed, changeInLength: delta, storageLength: len)
            }
        })
    }

    private func shiftFindHighlights(afterEditing edited: NSRange, changeInLength delta: Int, storageLength: Int) {
        let shift = { (range: NSRange) in
            EditorFindMatchHighlight.range(
                range, afterEditing: edited, changeInLength: delta, storageLength: storageLength
            )
        }
        appliedFindMatchHighlightSpan = appliedFindMatchHighlightSpan.flatMap(shift)
        appliedFindMatchHighlightMaterialisation = appliedFindMatchHighlightMaterialisation.flatMap(shift)
    }

    func attachFocusHandler(to textView: MarkdownSTTextView) {
        textView.windowAttachmentHandler = { [weak self, weak textView] _ in
            guard let self, let textView else { return }
            _ = focusPendingRequestIfPossible(in: textView)
            applyPendingNavigationIfPossible(in: textView)
        }
    }

    func focusIfNeeded(_ requestID: Int, textView: STTextView) {
        guard requestID > 0, lastHandledFocusRequestID != requestID else { return }
        if focus(requestID, textView: textView) {
            cancelPendingFocusRequest()
            return
        }
        pendingFocusRequestID = requestID
        pendingFocusTextView = textView
        focusRetryTask?.cancel()
        focusRetryTask = Task { @MainActor [weak self, weak textView] in
            for _ in 0 ..< 60 {
                guard await (try? Task.sleep(nanoseconds: 50_000_000)) != nil,
                      let self, let textView, pendingFocusRequestID == requestID else { return }
                if focusPendingRequestIfPossible(in: textView) { return }
            }
        }
    }

    func cancelPendingFocusRequest() {
        focusRetryTask?.cancel()
        focusRetryTask = nil
        pendingFocusRequestID = nil
        pendingFocusTextView = nil
    }

    private func focusPendingRequestIfPossible(in textView: STTextView) -> Bool {
        guard let reqID = pendingFocusRequestID, pendingFocusTextView === textView,
              focus(reqID, textView: textView) else { return false }
        cancelPendingFocusRequest()
        return true
    }

    private func focus(_ requestID: Int, textView: STTextView) -> Bool {
        guard textView.acceptsFirstResponder, let win = textView.window else { return false }
        if textView.selectedRange().location == NSNotFound { textView.textSelection = NSRange(0, 0) }
        guard win.firstResponder === textView || win.makeFirstResponder(textView) else { return false }
        lastHandledFocusRequestID = requestID
        return true
    }
}
