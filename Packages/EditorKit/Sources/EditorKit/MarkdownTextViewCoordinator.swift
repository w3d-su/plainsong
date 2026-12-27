import AppKit
import MarkdownCore
import STTextView
import SwiftUI

@MainActor
final class MarkdownTextViewCoordinator: @preconcurrency STTextViewDelegate {
    let documentBindingInstallationID = EditorDocumentBindingInstallationID()
    var installedDocument: EditorInstalledDocumentState
    var text: String {
        get { installedDocument.text }
        set { installedDocument.text = newValue }
    }

    var selection: NSRange? {
        get { installedDocument.selection }
        set { installedDocument.selection = newValue }
    }

    var isUpdating = false
    var lastNativeEdit: (binding: EditorDocumentBindingID, revision: Int)?
    var isChangingNativeText = false
    /// shouldChangeText already asked for the writer on behalf of the next native edit.
    var isNextNativeEditPreflighted = false
    var sourceHistoryObserver: CoordinatorNotificationObserver?
    var multiRangeUndo: UndoManager?
    var pendingDeletionOffsets = IndexSet()
    /// A pasteboard read may succeed even when App rolls back the resulting edit.
    var sourceRejectionGeneration: UInt64 = 0
    var guardedReplacementBase: EditorDocumentSourceSnapshot?
    var isUserEditing = false
    var lastAppliedHighlightRevision: Int?
    /// Reconciliation-only restart; ordinary accepted edits keep their existing route.
    var invalidateReconciledPresentation: (() -> Int)?
    var minimumReconciledHighlightRevision: Int?
    var reconciledSourcePresentationGeneration: UInt64 = 0
    var hasDeferredReconciliationPresentation = false
    /// Last successfully applied fold plan, retained in O(1) for hosted final-revision checks.
    var lastAppliedHighlightFoldPlan: WYSIWYGFoldPlan?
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
    /// Union of the ranges currently decorated, so removal searches there instead of walking
    /// every syntax run in the document.
    var appliedFindMatchHighlightSpan: NSRange?
    /// Padded viewport span the decoration was materialised for. Decoration refreshes when the
    /// viewport leaves it, not on every scroll tick.
    var appliedFindMatchHighlightMaterialisation: NSRange?
    weak var findHighlightStorage: NSTextStorage?
    var findHighlightEditObserver: CoordinatorNotificationObserver?
    var currentDocumentIdentity: EditorDocumentIdentity? {
        installedDocument.identity
    }

    var currentInstalledSourceSnapshot: EditorDocumentSourceSnapshot? {
        installedDocument.installedSourceSnapshot
    }

    var preparedDocumentTransitionGeneration: UInt64? {
        installedDocument.preparedCandidateGeneration
    }

    var navigationState = EditorNavigationStateMachine()
    var navigationRetryTask: Task<Void, Never>?
    var navigationInputDeferralTask: Task<Void, Never>?
    var isApplyingNavigation = false
    private(set) var lastHandledFocusRequestID: Int?
    private(set) var pendingFocusRequestID: Int?
    private weak var pendingFocusTextView: STTextView?
    private var focusRetryTask: Task<Void, Never>?
    var scrollProxy: EditorScrollProxy?
    var commandProxy: EditorCommandProxy?
    let editingBehaviorGuard = EditingBehaviorGuard()
    /// The run the next source edit from outside the editor may continue.
    var sourceEditTypingRun: EditorSourceEditTypingRun?
    var writerAuthorizedTextMutationDepth = 0
    weak var writerAuthorizedTextView: STTextView?
    var completionWorkspace: CompletionWorkspace = .empty
    var imageAssetInserter: EditorImageAssetInserter?
    var imageAssetContextID: String?
    var imageAssetInsertionGeneration: UInt64 = 0
    let imageThumbnailPresentationController = WYSIWYGImagePresentationController()
    var recentCompletionIDs: [String] = []
    var proposedCompletion: ProposedCompletionEdit?
    weak var completionAfterEdit: STTextView?
    var completionTriggerTask: Task<Void, Never>?
    var completionRequest: EditorCompletionRequest?
    var completionTask: Task<[Completion], Never>?
    weak var visibleRangeTextView: STTextView?
    var visibleRangeObserver: CoordinatorNotificationObserver?
    var visibleRangeChangeHandler: ((NSRange) -> Void)?
    var lastVisibleTextRange: NSRange?
    var lastCacheTrimSelection: NSRange?
    let textElementCacheTrimmer = EditorTextElementCacheTrimmer()
    var representableUpdateDepth = 0
    var selectionPublicationGeneration: UInt64 = 0
    var isSourceSynchronizationPending = false
    var asynchronousTextMutationLeaseCount = 0
    var isNativeSourceSynchronized = true
    let nativeSourceCache = EditorNativeSourceCache()
    var documentTransition = EditorDocumentTransitionState()
    /// Format ▸ Line Breaks: the confirmation sheet, replaceable in tests.
    var lineBreakConversionPresenter: any EditorLineBreakConversionPresenting =
        EditorLineBreakConversionAlertPresenter()
    var isLineBreakConversionSheetOpen = false

    var hasPendingWriterLease: Bool {
        isSourceSynchronizationPending || asynchronousTextMutationLeaseCount > 0 || multiRangeUndo != nil
    }

    init(text: Binding<String>, selection: Binding<NSRange?>) {
        installedDocument = EditorInstalledDocumentState(text: text, selection: selection)
    }
}

extension MarkdownTextViewCoordinator {
    func attachFocusHandler(to textView: MarkdownSTTextView) {
        textView.windowAttachmentHandler = { [weak self, weak textView] _ in
            guard let self, let textView else { return }
            focusPendingRequestIfPossible(in: textView)
            applyPendingNavigationIfPossible(in: textView)
        }
    }

    func detachFocusHandler(from textView: MarkdownSTTextView) {
        textView.windowAttachmentHandler = nil
        if pendingFocusTextView === textView {
            cancelPendingFocusRequest()
        }
        cancelPendingNavigationTasks()
    }

    func cancelPendingFocusRequest() {
        focusRetryTask?.cancel()
        focusRetryTask = nil
        pendingFocusRequestID = nil
        pendingFocusTextView = nil
    }

    func focusIfNeeded(_ requestID: Int, textView: STTextView) {
        guard requestID > 0,
              lastHandledFocusRequestID != requestID
        else {
            return
        }

        if focus(requestID, textView: textView) {
            cancelPendingFocusRequest()
            return
        }

        pendingFocusRequestID = requestID
        pendingFocusTextView = textView
        scheduleFocusRetry(for: requestID, textView: textView)
    }

    private func scheduleFocusRetry(for requestID: Int, textView: STTextView) {
        focusRetryTask?.cancel()
        focusRetryTask = Task { @MainActor [weak self, weak textView] in
            for _ in 0 ..< 60 {
                do {
                    try await Task.sleep(nanoseconds: 50_000_000)
                } catch {
                    return
                }

                guard let self, let textView else {
                    return
                }
                if pendingFocusRequestID != requestID {
                    return
                }
                if focusPendingRequestIfPossible(in: textView) {
                    return
                }
            }
        }
    }

    @discardableResult
    private func focusPendingRequestIfPossible(in textView: STTextView) -> Bool {
        guard let requestID = pendingFocusRequestID,
              pendingFocusTextView === textView
        else {
            return false
        }

        if focus(requestID, textView: textView) {
            cancelPendingFocusRequest()
            return true
        }

        return false
    }

    @discardableResult
    private func focus(_ requestID: Int, textView: STTextView) -> Bool {
        guard textView.acceptsFirstResponder,
              let window = textView.window
        else {
            return false
        }

        ensureInsertionPointIfNeeded(in: textView)

        guard window.firstResponder !== textView else {
            lastHandledFocusRequestID = requestID
            return true
        }

        guard window.makeFirstResponder(textView) else {
            return false
        }

        lastHandledFocusRequestID = requestID
        return true
    }

    private func ensureInsertionPointIfNeeded(in textView: STTextView) {
        guard textView.selectedRange().location == NSNotFound else {
            return
        }

        textView.textSelection = NSRange(location: 0, length: 0)
    }
}
