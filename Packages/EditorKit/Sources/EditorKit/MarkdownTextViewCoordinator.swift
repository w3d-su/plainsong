import AppKit
import MarkdownCore
import STTextView
import SwiftUI

@MainActor
final class MarkdownTextViewCoordinator: @preconcurrency STTextViewDelegate {
    let documentBindingInstallationID = EditorDocumentBindingInstallationID()
    var installedDocument: EditorInstalledDocumentState
    weak var liveTextView: MarkdownSTTextView?
    var publishesSelectionBinding = true

    var text: String {
        get { installedDocument.text }
        set { installedDocument.text = newValue }
    }

    var selection: NSRange? {
        get { installedDocument.selection }
        set { installedDocument.selection = newValue }
    }

    var isUpdating = false
    var isUserEditing = false
    var lastAppliedHighlightRevision: Int?
    var invalidateReconciledPresentation: (() -> Int)?
    var minimumReconciledHighlightRevision: Int?
    var reconciledSourcePresentationGeneration: UInt64 = 0
    var hasDeferredReconciliationPresentation = false
    var lastAppliedHighlightFoldPlan: WYSIWYGFoldPlan?

    // Direct off-main highlight pipeline (avoids SwiftUI @State rebuilds on keystrokes/scrolls).
    var highlightConfiguration: EditorHighlightConfiguration?
    private var lastHighlightDocumentIdentity: EditorDocumentIdentity?
    private let highlightScheduler = EditorHighlightScheduler()
    private let highlightViewport = EditorHighlightViewport()
    private var highlightRevision = 0
    private var userEditingResetGeneration: UInt64 = 0
    private var userEditingResetTask: Task<Void, Never>?

    var appliedFindMatchHighlight: EditorFindMatchHighlightRequest?
    var appliedFindHighlightDocument: EditorDocumentIdentity?
    var appliedFindMatchHighlightSpan: NSRange?
    var appliedFindMatchHighlightMaterialisation: NSRange?
    weak var findHighlightStorage: NSTextStorage?
    var findHighlightEditObserver: NotificationToken?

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
    var writerAuthorizedTextMutationDepth = 0
    weak var writerAuthorizedTextView: STTextView?
    var completionWorkspace: CompletionWorkspace = .empty
    var imageAssetInserter: EditorImageAssetInserter?
    var imageAssetContextID: String?
    var imageAssetInsertionGeneration: UInt64 = 0
    let imageThumbnailPresentationController = WYSIWYGImagePresentationController()
    var recentCompletionIDs: [String] = []
    var completionRequestID = 0
    var completionTask: Task<[Completion], Never>?

    weak var visibleRangeTextView: STTextView?
    var visibleRangeObserver: NotificationToken?
    var visibleRangeChangeHandler: ((NSRange) -> Void)?
    var lastVisibleTextRange: NSRange?
    var lastCacheTrimSelection: NSRange?
    let textElementCacheTrimmer = EditorTextElementCacheTrimmer()
    var markedTextCleanupTask: Task<Void, Never>?
    var representableUpdateDepth = 0
    var selectionPublicationGeneration: UInt64 = 0
    var isSourceSynchronizationPending = false
    var asynchronousTextMutationLeaseCount = 0
    var isNativeSourceSynchronized = true
    var documentTransition = EditorDocumentTransitionState()

    var hasPendingWriterLease: Bool {
        isSourceSynchronizationPending || asynchronousTextMutationLeaseCount > 0
    }

    init(text: Binding<String>, selection: Binding<NSRange?>) {
        installedDocument = EditorInstalledDocumentState(text: text, selection: selection)
    }

    func teardown(textView: MarkdownSTTextView) {
        highlightScheduler.cancel()
        userEditingResetTask?.cancel()
        userEditingResetTask = nil
        markedTextCleanupTask?.cancel()
        markedTextCleanupTask = nil
        findHighlightEditObserver = nil
        findHighlightStorage = nil
        detachFocusHandler(from: textView)
        detachPasteAndDragHandlers(from: textView)
        detachCommandProxy(from: textView)
        detachScrollProxy()
        detachVisibleRangeReporter()
        cancelCompletionRequest()
        cancelPendingNavigationTasks()
        invalidateDeferredSelectionPublication()
        detachDeferredDocumentTransitionInstallationHandler()
        invalidateReconciledPresentation = nil
        invalidateDeferredReconciledSourcePresentation()
        minimumReconciledHighlightRevision = nil
        revokeInstalledDocumentBinding()
        detachImageThumbnailPresentation(from: textView)
        textView.textDelegate = nil
        liveTextView = nil
    }
}

extension MarkdownTextViewCoordinator {
    func configureDirectHighlighting(
        _ configuration: EditorHighlightConfiguration?,
        documentIdentity: EditorDocumentIdentity?,
        didAssignWholeSource: Bool,
        in textView: MarkdownSTTextView
    ) {
        guard let configuration else {
            highlightConfiguration = nil
            highlightScheduler.cancel()
            return
        }
        let changed = highlightConfiguration != configuration
            || lastHighlightDocumentIdentity != documentIdentity
            || didAssignWholeSource
            || highlightRevision == 0
        highlightConfiguration = configuration
        lastHighlightDocumentIdentity = documentIdentity
        highlightScheduler.activate()
        if changed {
            scheduleDirectHighlight(in: textView)
        }
    }

    @discardableResult
    func scheduleDirectHighlight(in textView: MarkdownSTTextView) -> Int? {
        guard let configuration = highlightConfiguration else { return nil }
        let selection = textView.selectedRange()
        highlightViewport.beginRequest(selection: selection)
        highlightRevision += 1
        let scheduledRevision = highlightRevision
        highlightScheduler.restart(revision: scheduledRevision) { [weak self, weak textView] revision in
            guard let self, let textView else { return }
            await applyDirectHighlight(for: revision, configuration: configuration, in: textView)
        }
        return scheduledRevision
    }

    func noteVisibleRangeForDirectHighlight(_ range: NSRange, in textView: MarkdownSTTextView) {
        guard highlightConfiguration != nil, highlightViewport.update(range) else { return }
        scheduleDirectHighlight(in: textView)
    }

    func scheduleUserEditingReset() {
        userEditingResetGeneration &+= 1
        let generation = userEditingResetGeneration
        guard userEditingResetTask == nil else { return }
        userEditingResetTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            userEditingResetTask = nil
            if userEditingResetGeneration == generation {
                isUserEditing = false
            } else {
                scheduleUserEditingReset()
            }
        }
    }

    private func applyDirectHighlight(
        for revision: Int,
        configuration: EditorHighlightConfiguration,
        in textView: MarkdownSTTextView
    ) async {
        guard MarkdownEditorView.shouldApplyScheduledHighlight(
            revision: revision,
            currentRevision: highlightRevision,
            taskIsCancelled: Task.isCancelled
        ) else { return }

        guard let storage = MarkdownTextView.textStorage(of: textView) else { return }
        let source = ExactSourceText.nativeCopy(of: storage.mutableString) ?? storage.string
        let selection = textView.selectedRange()
        let requestedRange = highlightViewport.requestedRange ?? MarkdownEditorView.highlightRequestRange(
            visibleRange: highlightViewport.visibleRange,
            selection: selection
        )

        let highlighted = await MarkdownEditorView.highlightService.highlight(
            source,
            fileKind: configuration.fileKind,
            visibleRange: requestedRange,
            theme: configuration.editorTheme,
            customTheme: configuration.customTheme,
            fontName: configuration.fontName,
            fontSize: configuration.fontSize,
            developmentPresentation: configuration.developmentPresentation,
            selection: selection
        )

        guard MarkdownEditorView.shouldApplyScheduledHighlight(
                  revision: revision,
                  currentRevision: highlightRevision,
                  taskIsCancelled: Task.isCancelled
              ),
              canApplyHighlightRevision(revision),
              !isUserEditing,
              !textView.hasMarkedText()
        else { return }

        highlightViewport.didComplete(range: highlighted.range)
        let styled = HighlightedText(revision: revision, result: highlighted)
        isUpdating = true
        let previousFoldPlan = lastAppliedHighlightFoldPlan
        let didApply = MarkdownTextView.applyHighlightedText(styled, to: textView, previousFoldPlan: previousFoldPlan)
        if didApply {
            lastAppliedHighlightRevision = revision
            lastAppliedHighlightFoldPlan = highlighted.foldPlan
        }
        isUpdating = false
        if didApply {
            applyImageThumbnailPresentation(foldPlan: highlighted.foldPlan, in: textView, forceReapply: false)
        }
    }
}

extension MarkdownTextViewCoordinator {
    func refreshFindMatchHighlightAfterViewportChange(in textView: STTextView) {
        guard !isUpdating,
              !hasPendingWriterLease,
              !textView.hasMarkedText(),
              let request = appliedFindMatchHighlight,
              let visibleRange = lastVisibleTextRange,
              let applied = appliedFindMatchHighlightMaterialisation,
              !EditorFindMatchHighlight.range(applied, contains: visibleRange),
              let textStorage = MarkdownTextView.textStorage(of: textView)
        else { return }
        appliedFindMatchHighlightSpan = EditorFindMatchHighlight.apply(
            request,
            previous: .init(
                request: request, decoratedSpan: appliedFindMatchHighlightSpan, materialisation: applied
            ),
            visibleRange: visibleRange,
            to: textStorage
        )
        appliedFindMatchHighlightMaterialisation = EditorFindMatchHighlight.materialisationRange(
            for: visibleRange, storageLength: textStorage.length
        )
        textView.needsDisplay = true
    }

    func trackFindHighlightEdits(in textStorage: NSTextStorage) {
        guard findHighlightStorage !== textStorage else { return }
        findHighlightEditObserver = nil
        findHighlightStorage = textStorage
        findHighlightEditObserver = NotificationToken(NotificationCenter.default.addObserver(
            forName: NSTextStorage.didProcessEditingNotification,
            object: textStorage,
            queue: .main
        ) { [weak self] notification in
            guard let storage = notification.object as? NSTextStorage,
                  storage.editedMask.contains(.editedCharacters)
            else { return }
            let editedRange = storage.editedRange
            let changeInLength = storage.changeInLength
            let storageLength = storage.length
            MainActor.assumeIsolated { [weak self] in
                self?.findHighlightTextDidChange(
                    editedRange: editedRange, changeInLength: changeInLength, storageLength: storageLength
                )
            }
        })
    }

    private func findHighlightTextDidChange(editedRange: NSRange, changeInLength: Int, storageLength: Int) {
        appliedFindMatchHighlightSpan = appliedFindMatchHighlightSpan.flatMap {
            EditorFindMatchHighlight.range(
                $0, afterEditing: editedRange, changeInLength: changeInLength, storageLength: storageLength
            )
        }
        appliedFindMatchHighlightMaterialisation = appliedFindMatchHighlightMaterialisation.flatMap {
            EditorFindMatchHighlight.range(
                $0, afterEditing: editedRange, changeInLength: changeInLength, storageLength: storageLength
            )
        }
    }

    func attachFocusHandler(to textView: MarkdownSTTextView) {
        textView.windowAttachmentHandler = { [weak self, weak textView] _ in
            guard let self, let textView else { return }
            focusPendingRequestIfPossible(in: textView)
            applyPendingNavigationIfPossible(in: textView)
        }
    }

    func detachFocusHandler(from textView: MarkdownSTTextView) {
        textView.windowAttachmentHandler = nil
        if pendingFocusTextView === textView { cancelPendingFocusRequest() }
        cancelPendingNavigationTasks()
    }

    func cancelPendingFocusRequest() {
        focusRetryTask?.cancel()
        focusRetryTask = nil
        pendingFocusRequestID = nil
        pendingFocusTextView = nil
    }

    func focusIfNeeded(_ requestID: Int, textView: STTextView) {
        guard requestID > 0, lastHandledFocusRequestID != requestID else { return }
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
            for _ in 0 ..< 16 {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
                guard let self, let textView, pendingFocusRequestID == requestID else { return }
                if focusPendingRequestIfPossible(in: textView) { return }
            }
        }
    }

    @discardableResult
    private func focusPendingRequestIfPossible(in textView: STTextView) -> Bool {
        guard let requestID = pendingFocusRequestID, pendingFocusTextView === textView else { return false }
        if focus(requestID, textView: textView) {
            cancelPendingFocusRequest()
            return true
        }
        return false
    }

    @discardableResult
    private func focus(_ requestID: Int, textView: STTextView) -> Bool {
        guard textView.acceptsFirstResponder, let window = textView.window else { return false }
        if textView.selectedRange().location == NSNotFound {
            textView.textSelection = NSRange(location: 0, length: 0)
        }
        guard window.firstResponder === textView || window.makeFirstResponder(textView) else { return false }
        lastHandledFocusRequestID = requestID
        return true
    }
}
