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

    private let styledText: HighlightedText?
    private let showsLineNumbers: Bool
    private let editorTheme: MarkdownEditorTheme
    private let syntaxTheme: MarkdownSyntaxTheme
    private let focusRequestID: Int
    let documentIdentity: EditorDocumentIdentity?
    private let documentBindingID: EditorDocumentBindingID?
    private let onDocumentBindingLifecycle: ((EditorDocumentBindingLifecycleEvent) -> Void)?
    private let documentSourceContract: EditorDocumentSourceContract?
    private let navigationCommand: EditorNavigationCommand?
    let findMatchHighlight: EditorFindMatchHighlightRequest?
    private let font: NSFont
    private let lineHeightMultiple: CGFloat
    private let scrollProxy: EditorScrollProxy?
    private let commandProxy: EditorCommandProxy?
    private let completionWorkspace: CompletionWorkspace
    private let imageAssetInserter: EditorImageAssetInserter?
    private let imageAssetContextID: String?
    private let isWYSIWYGZeroWidthFoldingEnabled: Bool
    private let imageThumbnailPresentationConfiguration: EditorImageThumbnailConfiguration?
    private let onWYSIWYGMechanismFailure: ((String) -> Void)?
    private let onVisibleRangeChange: (NSRange) -> Void
    private let onReconciledSourcePresentationInvalidated: (() -> Int)?
    private let highlightConfiguration: EditorHighlightConfiguration?
    private let publishesSelectionBinding: Bool

    init(
        text: Binding<String>,
        styledText: HighlightedText?,
        selection: Binding<NSRange?>,
        showsLineNumbers: Bool,
        editorTheme: MarkdownEditorTheme = .standard,
        syntaxTheme: MarkdownSyntaxTheme? = nil,
        focusRequestID: Int = 0,
        documentIdentity: EditorDocumentIdentity? = nil,
        documentBindingID: EditorDocumentBindingID? = nil,
        onDocumentBindingLifecycle: ((EditorDocumentBindingLifecycleEvent) -> Void)? = nil,
        documentSourceContract: EditorDocumentSourceContract? = nil,
        navigationCommand: EditorNavigationCommand? = nil,
        findMatchHighlight: EditorFindMatchHighlightRequest? = nil,
        scrollProxy: EditorScrollProxy? = nil,
        commandProxy: EditorCommandProxy? = nil,
        completionWorkspace: CompletionWorkspace = .empty,
        imageAssetInserter: EditorImageAssetInserter? = nil,
        imageAssetContextID: String? = nil,
        isWYSIWYGZeroWidthFoldingEnabled: Bool = false,
        imageThumbnailPresentationConfiguration: EditorImageThumbnailConfiguration? = nil,
        onWYSIWYGMechanismFailure: ((String) -> Void)? = nil,
        onReconciledSourcePresentationInvalidated: (() -> Int)? = nil,
        highlightConfiguration: EditorHighlightConfiguration? = nil,
        publishesSelectionBinding: Bool = true,
        font: NSFont = MarkdownSyntaxHighlighter.defaultFont,
        lineHeightMultiple: CGFloat = 1.25,
        onVisibleRangeChange: @escaping (NSRange) -> Void = { _ in }
    ) {
        _text = text
        _selection = selection
        self.styledText = styledText
        self.showsLineNumbers = showsLineNumbers
        self.editorTheme = editorTheme
        self.syntaxTheme = syntaxTheme ?? MarkdownSyntaxTheme.builtIn(editorTheme)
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
        self.onReconciledSourcePresentationInvalidated = onReconciledSourcePresentationInvalidated
        self.highlightConfiguration = highlightConfiguration
        self.publishesSelectionBinding = publishesSelectionBinding
        self.font = font
        self.lineHeightMultiple = lineHeightMultiple
        self.onVisibleRangeChange = onVisibleRangeChange
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = MarkdownSTTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? MarkdownSTTextView else {
            assertionFailure("Expected MarkdownSTTextView.scrollableTextView() to contain a MarkdownSTTextView")
            return scrollView
        }

        let coordinator = context.coordinator
        coordinator.beginRepresentableUpdate()
        defer { coordinator.endRepresentableUpdate() }
        coordinator.liveTextView = textView
        coordinator.publishesSelectionBinding = publishesSelectionBinding
        coordinator.isUpdating = true
        textView.textDelegate = coordinator
        textView.highlightSelectedLine = true
        textView.isHorizontallyResizable = false
        textView.textSelection = NSRange()
        textView.font = font
        applyEditorChrome(to: textView)

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.setParagraphStyle(.default)
        paragraphStyle.lineHeightMultiple = lineHeightMultiple
        textView.defaultParagraphStyle = paragraphStyle

        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.isEditable = isEnabled
        textView.isSelectable = isEnabled
        textView.setAccessibilityIdentifier(EditorAccessibility.textViewIdentifier)

        textView.text = text
        coordinator.isUpdating = false
        let candidate = prepareCoordinatorInputs(coordinator, for: textView)
        let installation = coordinator.finishDocumentTransition(candidate, in: textView)
        coordinator.attachFocusHandler(to: textView)
        if installation != nil {
            updateNonDocumentCoordinatorInputs(coordinator, for: textView)
            applyWYSIWYGMechanismState(to: textView)
            updateImageThumbnailConfiguration(coordinator, for: textView)
            coordinator.attachPasteAndDragHandlers(to: textView)
            coordinator.attachVisibleRangeReporter(onVisibleRangeChange, to: textView)
            coordinator.configureDirectHighlighting(
                highlightConfiguration,
                documentIdentity: documentIdentity,
                didAssignWholeSource: true,
                in: textView
            )
            coordinator.focusIfNeeded(focusRequestID, textView: textView)
            coordinator.applyPendingNavigationIfPossible(in: textView)
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        updateRepresentedTextView(scrollView, coordinator: context.coordinator)
    }

    /// Takes exactly the size proposed by the parent pane so layout never follows content height.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: NSScrollView, context _: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        guard let textView = scrollView.documentView as? MarkdownSTTextView else { return }
        coordinator.teardown(textView: textView)
    }

    func updateRepresentedTextView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        guard let textView = scrollView.documentView as? MarkdownSTTextView else {
            assertionFailure("Expected MarkdownTextView to update a MarkdownSTTextView-backed scroll view")
            return
        }

        coordinator.beginRepresentableUpdate()
        defer { coordinator.endRepresentableUpdate() }
        coordinator.liveTextView = textView
        coordinator.publishesSelectionBinding = publishesSelectionBinding
        let candidate = prepareCoordinatorInputs(coordinator, for: textView)
        coordinator.attachFocusHandler(to: textView)
        let didAssignWholeSource = applyIncomingTextIfNeeded(candidate, to: textView, coordinator: coordinator)
        let installation = coordinator.finishDocumentTransition(candidate, in: textView)

        if installation != nil {
            completeDocumentInstallation(
                candidate,
                didAssignWholeSource: didAssignWholeSource,
                in: textView,
                coordinator: coordinator
            )
        } else {
            applyEditorChrome(to: textView)
        }
        coordinator.isUserEditing = false
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, selection: $selection)
    }
}

extension MarkdownTextView {
    @MainActor
    @discardableResult
    static func applyHighlightedText(
        _ styledText: HighlightedText,
        to textView: STTextView,
        previousFoldPlan: WYSIWYGFoldPlan? = nil
    ) -> Bool {
        applyHighlightedTextPreservingPresentationMarkers(
            styledText,
            to: textView,
            previousFoldPlan: previousFoldPlan
        )
    }

    @MainActor
    static func textStorage(of textView: STTextView) -> NSTextStorage? {
        (textView.textContentManager as? NSTextContentStorage)?.textStorage
    }

    @MainActor
    static func visibleTextRange(of textView: STTextView) -> NSRange? {
        guard let textStorage = textStorage(of: textView) else { return nil }
        let textLength = textStorage.length
        guard textLength > 0 else { return NSRange(location: 0, length: 0) }
        let layoutManager = textView.textLayoutManager
        let contentManager = textView.textContentManager
        guard let viewportRange = layoutManager.textViewportLayoutController.viewportRange else {
            return textView.selectedRange().clamped(toLength: textLength)
        }
        let documentStart = contentManager.documentRange.location
        let start = contentManager.offset(from: documentStart, to: viewportRange.location)
        let end = contentManager.offset(from: documentStart, to: viewportRange.endLocation)
        guard start != NSNotFound, end != NSNotFound else {
            return textView.selectedRange().clamped(toLength: textLength)
        }
        return NSRange(location: min(start, end), length: max(0, end - start)).clamped(toLength: textLength)
    }

    @MainActor
    static func plainTextMatches(_ textView: STTextView, _ candidate: String) -> Bool {
        guard let textStorage = textStorage(of: textView) else { return false }
        return ExactSourceText.matches(storage: textStorage.mutableString, source: candidate)
    }

    func applyEditorChrome(to textView: MarkdownSTTextView) {
        EditorSyntaxThemeChrome.apply(
            syntaxTheme,
            showsLineNumbers: showsLineNumbers,
            font: font,
            to: textView
        )
    }

    func applyFindMatchHighlightIfNeeded(_ coordinator: Coordinator, to textView: MarkdownSTTextView) {
        let documentChanged = coordinator.appliedFindHighlightDocument != documentIdentity
        guard let textStorage = Self.textStorage(of: textView) else { return }
        coordinator.trackFindHighlightEdits(in: textStorage)

        let visibleRange = coordinator.lastVisibleTextRange
        let viewportLeftMaterialisedWindow: Bool = if findMatchHighlight == nil {
            false
        } else if let visibleRange, let applied = coordinator.appliedFindMatchHighlightMaterialisation {
            !EditorFindMatchHighlight.range(applied, contains: visibleRange)
        } else {
            coordinator.appliedFindMatchHighlightMaterialisation == nil
        }

        guard documentChanged
            || coordinator.appliedFindMatchHighlight != findMatchHighlight
            || viewportLeftMaterialisedWindow
        else { return }
        let previousRequest = documentChanged ? nil : coordinator.appliedFindMatchHighlight
        coordinator.appliedFindMatchHighlightSpan = EditorFindMatchHighlight.apply(
            findMatchHighlight,
            previousRequest: previousRequest,
            visibleRange: visibleRange,
            previouslyDecorated: coordinator.appliedFindMatchHighlightSpan,
            previousMaterialisation: documentChanged ? nil : coordinator.appliedFindMatchHighlightMaterialisation,
            to: textStorage
        )
        coordinator.appliedFindMatchHighlightMaterialisation = findMatchHighlight == nil
            ? nil
            : EditorFindMatchHighlight.materialisationRange(for: visibleRange, storageLength: textStorage.length)
        coordinator.appliedFindMatchHighlight = findMatchHighlight
        coordinator.appliedFindHighlightDocument = documentIdentity
        textView.needsDisplay = true
    }

    private func applyIncomingTextIfNeeded(
        _ candidate: EditorDocumentTransitionCandidate,
        to textView: MarkdownSTTextView,
        coordinator: Coordinator
    ) -> Bool {
        guard !coordinator.canProveCurrentInstalledSource(for: candidate),
              !coordinator.hasPendingWriterLease,
              !coordinator.isUserEditing,
              !textView.hasMarkedText()
        else { return false }
        guard !coordinator.nativeTextMatches(textView, candidate.sourceText, recordingFor: candidate) else {
            return false
        }
        coordinator.assignWholeSource(candidate.sourceText, to: textView)
        coordinator.notePreparedNativeSource(candidate)
        return true
    }

    private func prepareCoordinatorInputs(
        _ coordinator: Coordinator,
        for textView: MarkdownSTTextView
    ) -> EditorDocumentTransitionCandidate {
        coordinator.setDeferredDocumentTransitionInstallationHandler { [self] coordinator, candidate, textView in
            completeDocumentInstallation(candidate, didAssignWholeSource: true, in: textView, coordinator: coordinator)
        }
        return coordinator.prepareDocumentTransition(
            text: $text,
            selection: $selection,
            documentIdentity: documentIdentity,
            documentBindingID: documentBindingID,
            onDocumentBindingLifecycle: onDocumentBindingLifecycle,
            documentSourceContract: documentSourceContract,
            navigationCommand: navigationCommand,
            in: textView
        )
    }

    private func completeDocumentInstallation(
        _ candidate: EditorDocumentTransitionCandidate,
        didAssignWholeSource: Bool,
        in textView: MarkdownSTTextView,
        coordinator: Coordinator
    ) {
        updateNonDocumentCoordinatorInputs(coordinator, for: textView)
        coordinator.attachPasteAndDragHandlers(to: textView)
        coordinator.attachVisibleRangeReporter(onVisibleRangeChange, to: textView)
        applyWYSIWYGMechanismState(to: textView)
        updateImageThumbnailConfiguration(coordinator, for: textView)
        coordinator.focusIfNeeded(focusRequestID, textView: textView)

        // Apply base font and theme chrome BEFORE syntax highlights so a font change
        // never wipes freshly applied styled-run fonts.
        if textView.isEditable != isEnabled { textView.isEditable = isEnabled }
        if textView.isSelectable != isEnabled { textView.isSelectable = isEnabled }
        if textView.font.fontName != font.fontName || textView.font.pointSize != font.pointSize {
            textView.font = font
        }
        applyEditorChrome(to: textView)

        let didApplyStyledText = applyStyledTextIfNeeded(to: textView, coordinator: coordinator)
        if didApplyStyledText, let styledText {
            coordinator.applyImageThumbnailPresentation(
                foldPlan: styledText.foldPlan, in: textView, forceReapply: false
            )
        }
        coordinator.configureDirectHighlighting(
            highlightConfiguration,
            documentIdentity: documentIdentity,
            didAssignWholeSource: didAssignWholeSource,
            in: textView
        )
        applyFindMatchHighlightIfNeeded(coordinator, to: textView)

        if let proposedSelection = candidate.requestedSelection,
           !textView.hasMarkedText(),
           textView.textSelection != proposedSelection
        {
            let textLength = Self.textStorage(of: textView)?.length ?? 0
            textView.textSelection = proposedSelection.clamped(toLength: textLength)
        }
        coordinator.applyPendingNavigationIfPossible(in: textView)
        coordinator.isUserEditing = false
    }

    private func updateNonDocumentCoordinatorInputs(_ coordinator: Coordinator, for textView: MarkdownSTTextView) {
        coordinator.invalidateReconciledPresentation = onReconciledSourcePresentationInvalidated
        coordinator.attachScrollProxy(scrollProxy, to: textView)
        coordinator.attachCommandProxy(commandProxy, to: textView)
        coordinator.updateCompletionWorkspace(completionWorkspace)
        coordinator.updateImageAssetInserter(imageAssetInserter)
        coordinator.updateImageAssetContextID(imageAssetContextID)
    }

    private func applyWYSIWYGMechanismState(to textView: MarkdownSTTextView) {
        let didApply = textView.setWYSIWYGZeroWidthFoldingEnabled(isWYSIWYGZeroWidthFoldingEnabled)
        guard isWYSIWYGZeroWidthFoldingEnabled, !didApply else { return }
        onWYSIWYGMechanismFailure?("TextKit 2 content storage was unavailable for WYSIWYG folding")
    }

    @discardableResult
    private func applyStyledTextIfNeeded(to textView: STTextView, coordinator: Coordinator) -> Bool {
        guard let styledText,
              styledText.revision != coordinator.lastAppliedHighlightRevision,
              coordinator.canApplyHighlightRevision(styledText.revision),
              !coordinator.isUserEditing,
              !textView.hasMarkedText()
        else { return false }

        coordinator.isUpdating = true
        let previousFoldPlan = coordinator.lastAppliedHighlightFoldPlan
        let didApply = Self.applyHighlightedText(styledText, to: textView, previousFoldPlan: previousFoldPlan)
        if didApply {
            coordinator.lastAppliedHighlightRevision = styledText.revision
            coordinator.lastAppliedHighlightFoldPlan = styledText.foldPlan
        }
        coordinator.isUpdating = false
        return didApply
    }

    private func updateImageThumbnailConfiguration(_ coordinator: Coordinator, for textView: MarkdownSTTextView) {
        coordinator.updateImageThumbnailPresentationConfiguration(
            imageThumbnailPresentationConfiguration,
            documentIdentity: documentIdentity,
            isPresentationEnabled: isWYSIWYGZeroWidthFoldingEnabled,
            in: textView
        )
    }
}
