import AppKit
import MarkdownCore
import STTextView
import SwiftUI

/// STTextView wrapper with a String-only typing hot path and direct coordinator highlighting.
struct MarkdownTextView: NSViewRepresentable {
    typealias Coordinator = MarkdownTextViewCoordinator

    @Environment(\.isEnabled) private var isEnabled
    @Binding private var text: String
    @Binding private var selection: NSRange?

    private let styledText: HighlightedText?, showsLineNumbers: Bool
    private let editorTheme: MarkdownEditorTheme, syntaxTheme: MarkdownSyntaxTheme, focusRequestID: Int
    let documentIdentity: EditorDocumentIdentity?
    private let documentBindingID: EditorDocumentBindingID?
    private let onDocumentBindingLifecycle: ((EditorDocumentBindingLifecycleEvent) -> Void)?
    private let documentSourceContract: EditorDocumentSourceContract?
    private let navigationCommand: EditorNavigationCommand?
    let findMatchHighlight: EditorFindMatchHighlightRequest?
    private let font: NSFont, lineHeightMultiple: CGFloat, scrollProxy: EditorScrollProxy?
    private var commandProxy: EditorCommandProxy?
    private let completionWorkspace: CompletionWorkspace
    private let imageAssetInserter: EditorImageAssetInserter?, imageAssetContextID: String?
    private let isWYSIWYGZeroWidthFoldingEnabled: Bool
    private let imageThumbnailPresentationConfiguration: EditorImageThumbnailConfiguration?
    private let onWYSIWYGMechanismFailure: ((String) -> Void)?
    private let onVisibleRangeChange: (NSRange) -> Void, onReconciledInvalidated: (() -> Int)?
    private let highlightConfiguration: EditorHighlightConfiguration?, publishesSelectionBinding: Bool

    init(
        text: Binding<String>, styledText: HighlightedText?, selection: Binding<NSRange?>, showsLineNumbers: Bool,
        editorTheme: MarkdownEditorTheme = .standard, syntaxTheme: MarkdownSyntaxTheme? = nil, focusRequestID: Int = 0,
        documentIdentity: EditorDocumentIdentity? = nil, documentBindingID: EditorDocumentBindingID? = nil,
        onDocumentBindingLifecycle: ((EditorDocumentBindingLifecycleEvent) -> Void)? = nil,
        documentSourceContract: EditorDocumentSourceContract? = nil,
        navigationCommand: EditorNavigationCommand? = nil, findMatchHighlight: EditorFindMatchHighlightRequest? = nil,
        scrollProxy: EditorScrollProxy? = nil, commandProxy: EditorCommandProxy? = nil,
        completionWorkspace: CompletionWorkspace = .empty,
        imageAssetInserter: EditorImageAssetInserter? = nil, imageAssetContextID: String? = nil,
        isWYSIWYGZeroWidthFoldingEnabled: Bool = false,
        imageThumbnailPresentationConfiguration: EditorImageThumbnailConfiguration? = nil,
        onWYSIWYGMechanismFailure: ((String) -> Void)? = nil,
        onReconciledSourcePresentationInvalidated reconciledInvalidated: (() -> Int)? = nil,
        highlightConfiguration: EditorHighlightConfiguration? = nil, publishesSelectionBinding: Bool = true,
        font: NSFont = MarkdownSyntaxHighlighter.defaultFont, lineHeightMultiple: CGFloat = 1.25,
        onVisibleRangeChange: @escaping (NSRange) -> Void = { _ in }
    ) {
        _text = text
        _selection = selection
        self.styledText = styledText
        self.showsLineNumbers = showsLineNumbers
        self.editorTheme = editorTheme
        self.syntaxTheme = syntaxTheme ?? .builtIn(editorTheme)
        self.focusRequestID = focusRequestID
        self.documentIdentity = documentIdentity
        self.documentBindingID = documentBindingID
        self.onDocumentBindingLifecycle = onDocumentBindingLifecycle
        self.documentSourceContract = documentSourceContract
        self.navigationCommand = navigationCommand
        self.findMatchHighlight = findMatchHighlight
        self.scrollProxy = scrollProxy
        self.commandProxy = commandProxy
        self.completionWorkspace = completionWorkspace
        self.imageAssetInserter = imageAssetInserter
        self.imageAssetContextID = imageAssetContextID
        self.isWYSIWYGZeroWidthFoldingEnabled = isWYSIWYGZeroWidthFoldingEnabled
        self.imageThumbnailPresentationConfiguration = imageThumbnailPresentationConfiguration
        self.onWYSIWYGMechanismFailure = onWYSIWYGMechanismFailure
        onReconciledInvalidated = reconciledInvalidated
        self.highlightConfiguration = highlightConfiguration
        self.publishesSelectionBinding = publishesSelectionBinding
        self.font = font
        self.lineHeightMultiple = lineHeightMultiple
        self.onVisibleRangeChange = onVisibleRangeChange
    }

    func withCommandProxy(_ proxy: EditorCommandProxy) -> Self {
        var copy = self
        copy.commandProxy = proxy
        return copy
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = MarkdownSTTextView.scrollableTextView()
        guard let textView = scroll.documentView as? MarkdownSTTextView else {
            assertionFailure("Expected MarkdownSTTextView")
            return scroll
        }
        let coord = context.coordinator
        coord.beginRepresentableUpdate()
        defer { coord.endRepresentableUpdate() }
        coord.liveTextView = textView
        coord.publishesSelectionBinding = publishesSelectionBinding
        coord.isUpdating = true
        textView.textDelegate = coord
        textView.highlightSelectedLine = true
        textView.isHorizontallyResizable = false
        textView.textSelection = NSRange()
        textView.font = font
        applyEditorChrome(to: textView)
        let para = NSMutableParagraphStyle()
        para.setParagraphStyle(.default)
        para.lineHeightMultiple = lineHeightMultiple
        textView.defaultParagraphStyle = para
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.isEditable = isEnabled
        textView.isSelectable = isEnabled
        textView.setAccessibilityIdentifier(EditorAccessibility.textViewIdentifier)
        textView.text = text
        coord.isUpdating = false
        let candidate = prepareCoordinatorInputs(coord, for: textView)
        coord.attachFocusHandler(to: textView)
        if coord.finishDocumentTransition(candidate, in: textView) {
            attachCommonInputs(coord, for: textView)
            coord.configureDirectHighlighting(
                highlightConfiguration, documentIdentity: documentIdentity, didAssignWholeSource: true, in: textView
            )
            coord.focusIfNeeded(focusRequestID, textView: textView)
            coord.applyPendingNavigationIfPossible(in: textView)
        }
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        updateRepresentedTextView(scrollView, coordinator: context.coordinator)
    }

    /// The editor takes exactly the size its pane proposes and reads nothing from its text,
    /// so its size never follows content (R17). The workspace window has no minimum size:
    /// without this, SwiftUI's default sizing on macOS 15 kept the scroll view at an
    /// earlier, taller height when the window shrank, pushing Preview and the status bar
    /// out of the window. An unspecified dimension (an ideal-size query) keeps the default.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: NSScrollView, context _: Context) -> CGSize? {
        proposal.width.flatMap { width in proposal.height.map { CGSize(width: width, height: $0) } }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        if let tv = scrollView.documentView as? MarkdownSTTextView { coordinator.teardown(textView: tv) }
    }

    /// Shared implementation kept internal so coordinator-reuse regressions exercise
    /// the same ordering as `NSViewRepresentable.updateNSView`.
    func updateRepresentedTextView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        guard let tv = scrollView.documentView as? MarkdownSTTextView else {
            assertionFailure("Expected MarkdownSTTextView")
            return
        }
        coordinator.beginRepresentableUpdate()
        defer { coordinator.endRepresentableUpdate() }
        // A composition or a pending image can defer installation of the next document.
        // Revoking input must take effect on the current one immediately.
        if !isEnabled, tv.isEditable { tv.isEditable = false }
        coordinator.liveTextView = tv
        coordinator.publishesSelectionBinding = publishesSelectionBinding
        let candidate = prepareCoordinatorInputs(coordinator, for: tv)
        coordinator.attachFocusHandler(to: tv)
        let canAssign = !coordinator.canProveCurrentInstalledSource(for: candidate)
            && !coordinator.hasPendingWriterLease && !coordinator.isUserEditing && !tv.hasMarkedText()
        let didAssign = canAssign && !coordinator.nativeTextMatches(tv, candidate.sourceText, recordingFor: candidate)
        if didAssign {
            coordinator.assignWholeSource(candidate.sourceText, to: tv)
            coordinator.preparedNativeSourceGeneration = candidate.generation
        }
        if coordinator.finishDocumentTransition(candidate, in: tv) {
            completeDocumentInstallation(candidate, didAssignWholeSource: didAssign, in: tv, coordinator: coordinator)
        } else { applyEditorChrome(to: tv) }
        coordinator.isUserEditing = false
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, selection: $selection)
    }
}

@MainActor
extension MarkdownTextView {
    static func textStorage(of textView: STTextView) -> NSTextStorage? {
        (textView.textContentManager as? NSTextContentStorage)?.textStorage
    }

    static func visibleTextRange(of textView: STTextView) -> NSRange? {
        guard let storage = textStorage(of: textView) else { return nil }
        let len = storage.length
        guard len > 0 else { return NSRange(0, 0) }
        let cm = textView.textContentManager
        guard let vp = textView.textLayoutManager.textViewportLayoutController.viewportRange else {
            return textView.selectedRange().clamped(toLength: len)
        }
        let doc = cm.documentRange.location
        let lo = cm.offset(from: doc, to: vp.location), hi = cm.offset(from: doc, to: vp.endLocation)
        guard lo != NSNotFound, hi != NSNotFound else { return textView.selectedRange().clamped(toLength: len) }
        return NSRange(min(lo, hi), max(0, hi - lo)).clamped(toLength: len)
    }

    /// Cheap length check first; the full comparison only runs when lengths match.
    static func plainTextMatches(_ textView: STTextView, _ candidate: String) -> Bool {
        textStorage(of: textView).map { ExactSourceText.matches(storage: $0.mutableString, source: candidate) } ?? false
    }

    func applyEditorChrome(to textView: MarkdownSTTextView) {
        let th = syntaxTheme
        if textView.backgroundColor != th.backgroundColor { textView.backgroundColor = th.backgroundColor }
        if textView.insertionPointColor != th.caretColor { textView.insertionPointColor = th.caretColor }
        if textView.editorSelectionColor != th.selectionColor { textView.editorSelectionColor = th.selectionColor }
        textView.setLineNumberGutterStyle(.init(showing: showsLineNumbers, syntaxTheme: th, font: font))
    }

    private func prepareCoordinatorInputs(
        _ coordinator: Coordinator, for textView: MarkdownSTTextView
    ) -> EditorDocumentTransitionCandidate {
        coordinator.deferredInstallationHandler = { [self] coord, cand, didAssign, tv in
            completeDocumentInstallation(cand, didAssignWholeSource: didAssign, in: tv, coordinator: coord)
        }
        return coordinator.prepareDocumentTransition(
            text: $text, selection: $selection, documentIdentity: documentIdentity,
            documentBindingID: documentBindingID, onDocumentBindingLifecycle: onDocumentBindingLifecycle,
            documentSourceContract: documentSourceContract, navigationCommand: navigationCommand, in: textView
        )
    }

    private func attachCommonInputs(_ coord: Coordinator, for tv: MarkdownSTTextView) {
        coord.invalidateReconciledPresentation = onReconciledInvalidated
        coord.attachScrollProxy(scrollProxy, to: tv)
        coord.attachCommandProxy(commandProxy, to: tv)
        coord.updateCompletionWorkspace(completionWorkspace)
        coord.updateImageAssetInserter(imageAssetInserter)
        coord.updateImageAssetContextID(imageAssetContextID)
        if !tv.setWYSIWYGZeroWidthFoldingEnabled(isWYSIWYGZeroWidthFoldingEnabled), isWYSIWYGZeroWidthFoldingEnabled {
            onWYSIWYGMechanismFailure?("TextKit 2 content storage was unavailable for WYSIWYG folding")
        }
        coord.updateImageThumbnailPresentationConfiguration(
            imageThumbnailPresentationConfiguration, documentIdentity: documentIdentity,
            isPresentationEnabled: isWYSIWYGZeroWidthFoldingEnabled, in: tv
        )
        coord.attachPasteAndDragHandlers(to: tv)
        coord.attachVisibleRangeReporter(onVisibleRangeChange, to: tv)
    }

    private func completeDocumentInstallation(
        _ candidate: EditorDocumentTransitionCandidate, didAssignWholeSource: Bool,
        in tv: MarkdownSTTextView, coordinator coord: Coordinator
    ) {
        attachCommonInputs(coord, for: tv)
        coord.focusIfNeeded(focusRequestID, textView: tv)
        if tv.isEditable != isEnabled { tv.isEditable = isEnabled }
        if tv.isSelectable != isEnabled { tv.isSelectable = isEnabled }
        if tv.font.fontName != font.fontName || tv.font.pointSize != font.pointSize {
            coord.isUpdating = true
            tv.font = font
            coord.isUpdating = false
        }
        applyEditorChrome(to: tv)
        if let styled = styledText, styled.revision != coord.lastAppliedHighlightRevision,
           coord.canApplyHighlightRevision(styled.revision), !coord.isUserEditing, !tv.hasMarkedText()
        {
            coord.isUpdating = true
            let ok = Self.applyHighlightedText(styled, to: tv, previousFoldPlan: coord.lastAppliedHighlightFoldPlan)
            if ok {
                coord.lastAppliedHighlightRevision = styled.revision
                coord.lastAppliedHighlightFoldPlan = styled.foldPlan
            }
            coord.isUpdating = false
            if ok { coord.applyImageThumbnailPresentation(foldPlan: styled.foldPlan, in: tv, forceReapply: false) }
        }
        coord.configureDirectHighlighting(
            highlightConfiguration, documentIdentity: documentIdentity, didAssignWholeSource: didAssignWholeSource,
            in: tv
        )
        applyFindMatchHighlightIfNeeded(coord, to: tv)
        if let proposed = candidate.requestedSelection, !tv.hasMarkedText(), tv.textSelection != proposed {
            tv.textSelection = proposed.clamped(toLength: Self.textStorage(of: tv)?.length ?? 0)
        }
        coord.applyPendingNavigationIfPossible(in: tv)
        coord.isUserEditing = false
    }

    /// Applies find-match decoration when the request, or the document it belongs to, changed (F8).
    ///
    /// A `nil` request must still reach `apply` when something is currently decorated — that is
    /// how closing the find bar clears its highlight. Bookkeeping therefore may only be
    /// forgotten on a real document identity change, never on an ordinary update.
    func applyFindMatchHighlightIfNeeded(_ coord: Coordinator, to textView: MarkdownSTTextView) {
        guard let storage = Self.textStorage(of: textView) else { return }
        coord.trackFindHighlightEdits(in: storage)
        let hl = EditorFindMatchHighlight.self, docChanged = coord.appliedFindHighlightDocument != documentIdentity
        let vis = coord.lastVisibleTextRange, mat = coord.appliedFindMatchHighlightMaterialisation
        let leftWindow = findMatchHighlight != nil
            && (vis.flatMap { cur in mat.map { !hl.range($0, contains: cur) } } ?? (mat == nil))
        guard docChanged || coord.appliedFindMatchHighlight != findMatchHighlight || leftWindow else { return }
        let prev = EditorFindMatchHighlight.PreviousHighlightState(
            request: docChanged ? nil : coord.appliedFindMatchHighlight,
            decoratedSpan: coord.appliedFindMatchHighlightSpan, materialisation: docChanged ? nil : mat
        )
        coord.appliedFindMatchHighlightSpan = hl.apply(
            findMatchHighlight,
            previous: prev,
            visibleRange: vis,
            to: storage
        )
        coord.appliedFindMatchHighlightMaterialisation = findMatchHighlight == nil
            ? nil : hl.materialisationRange(for: vis, storageLength: storage.length)
        coord.appliedFindMatchHighlight = findMatchHighlight
        coord.appliedFindHighlightDocument = documentIdentity
        textView.needsDisplay = true
    }
}
