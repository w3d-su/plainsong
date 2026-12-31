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
        _text = text; _selection = selection; self.styledText = styledText; self.showsLineNumbers = showsLineNumbers
        self.editorTheme = editorTheme; self.syntaxTheme = syntaxTheme ?? .builtIn(editorTheme)
        self.focusRequestID = focusRequestID; self.documentIdentity = documentIdentity
        self.documentBindingID = documentBindingID; self.onDocumentBindingLifecycle = onDocumentBindingLifecycle
        self.documentSourceContract = documentSourceContract; self.navigationCommand = navigationCommand
        self.findMatchHighlight = findMatchHighlight; self.scrollProxy = scrollProxy; self.commandProxy = commandProxy
        self.completionWorkspace = completionWorkspace; self.imageAssetInserter = imageAssetInserter
        self.imageAssetContextID = imageAssetContextID
        self.isWYSIWYGZeroWidthFoldingEnabled = isWYSIWYGZeroWidthFoldingEnabled
        self.imageThumbnailPresentationConfiguration = imageThumbnailPresentationConfiguration
        self.onWYSIWYGMechanismFailure = onWYSIWYGMechanismFailure; onReconciledInvalidated = reconciledInvalidated
        self.highlightConfiguration = highlightConfiguration; self.publishesSelectionBinding = publishesSelectionBinding
        self.font = font; self.lineHeightMultiple = lineHeightMultiple; self.onVisibleRangeChange = onVisibleRangeChange
    }

    func withCommandProxy(_ proxy: EditorCommandProxy) -> Self {
        var copy = self; copy.commandProxy = proxy; return copy
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = MarkdownSTTextView.scrollableTextView()
        guard let textView = scroll.documentView as? MarkdownSTTextView else {
            assertionFailure("Expected MarkdownSTTextView"); return scroll
        }
        let coord = context.coordinator
        coord.beginRepresentableUpdate(); defer { coord.endRepresentableUpdate() }
        coord.liveTextView = textView; coord.publishesSelectionBinding = publishesSelectionBinding
        coord.isUpdating = true; textView.textDelegate = coord
        textView.highlightSelectedLine = true; textView.isHorizontallyResizable = false
        textView.textSelection = NSRange(); textView.font = font; applyEditorChrome(to: textView)
        let para = NSMutableParagraphStyle(); para.setParagraphStyle(.default)
        para.lineHeightMultiple = lineHeightMultiple; textView.defaultParagraphStyle = para
        textView.isAutomaticSpellingCorrectionEnabled = false; textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false; textView.isAutomaticTextCompletionEnabled = false
        textView.isEditable = isEnabled; textView.isSelectable = isEnabled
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

    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: NSScrollView, context _: Context) -> CGSize? {
        proposal.width.flatMap { width in proposal.height.map { CGSize(width: width, height: $0) } }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        if let tv = scrollView.documentView as? MarkdownSTTextView { coordinator.teardown(textView: tv) }
    }

    func updateRepresentedTextView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        guard let tv = scrollView.documentView as? MarkdownSTTextView else {
            assertionFailure("Expected MarkdownSTTextView"); return
        }
        coordinator.beginRepresentableUpdate(); defer { coordinator.endRepresentableUpdate() }
        coordinator.liveTextView = tv; coordinator.publishesSelectionBinding = publishesSelectionBinding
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
        coordinator.deferredInstallationHandler = { [self] coord, cand, tv in
            completeDocumentInstallation(cand, didAssignWholeSource: true, in: tv, coordinator: coord)
        }
        return coordinator.prepareDocumentTransition(
            text: $text, selection: $selection, documentIdentity: documentIdentity,
            documentBindingID: documentBindingID, onDocumentBindingLifecycle: onDocumentBindingLifecycle,
            documentSourceContract: documentSourceContract, navigationCommand: navigationCommand, in: textView
        )
    }

    private func attachCommonInputs(_ coord: Coordinator, for tv: MarkdownSTTextView) {
        coord.invalidateReconciledPresentation = onReconciledInvalidated
        coord.attachScrollProxy(scrollProxy, to: tv); coord.attachCommandProxy(commandProxy, to: tv)
        coord.updateCompletionWorkspace(completionWorkspace); coord.updateImageAssetInserter(imageAssetInserter)
        coord.updateImageAssetContextID(imageAssetContextID)
        if !tv.setWYSIWYGZeroWidthFoldingEnabled(isWYSIWYGZeroWidthFoldingEnabled), isWYSIWYGZeroWidthFoldingEnabled {
            onWYSIWYGMechanismFailure?("TextKit 2 content storage was unavailable for WYSIWYG folding")
        }
        coord.updateImageThumbnailPresentationConfiguration(
            imageThumbnailPresentationConfiguration, documentIdentity: documentIdentity,
            isPresentationEnabled: isWYSIWYGZeroWidthFoldingEnabled, in: tv
        )
        coord.attachPasteAndDragHandlers(to: tv); coord.attachVisibleRangeReporter(onVisibleRangeChange, to: tv)
    }

    private func completeDocumentInstallation(
        _ candidate: EditorDocumentTransitionCandidate, didAssignWholeSource: Bool,
        in tv: MarkdownSTTextView, coordinator coord: Coordinator
    ) {
        attachCommonInputs(coord, for: tv); coord.focusIfNeeded(focusRequestID, textView: tv)
        if tv.isEditable != isEnabled { tv.isEditable = isEnabled }
        if tv.isSelectable != isEnabled { tv.isSelectable = isEnabled }
        if tv.font.fontName != font.fontName || tv.font.pointSize != font.pointSize {
            coord.isUpdating = true; tv.font = font; coord.isUpdating = false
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
        coord.applyPendingNavigationIfPossible(in: tv); coord.isUserEditing = false
    }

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
        coord.appliedFindMatchHighlight = findMatchHighlight; coord.appliedFindHighlightDocument = documentIdentity
        textView.needsDisplay = true
    }

    /// Applies highlight attributes in place without bridging through `AttributedString` on
    /// production runs, preserving active image projections and find-match decorations.
    @discardableResult
    static func applyHighlightedText(
        _ styledText: HighlightedText, to textView: STTextView, previousFoldPlan: WYSIWYGFoldPlan? = nil
    ) -> Bool {
        guard !textView.hasMarkedText(), let storage = textStorage(of: textView) else { return false }
        let target = styledText.range.clamped(toLength: storage.length)
        let incomingLen = switch styledText.payload {
        case let .runs(res): (res.sourceFragment as NSString).length
        case let .attributed(attr): NSAttributedString(attr).length
        }
        guard target.length == incomingLen,
              incomingLen == 0 || ExactSourceText.matches(
                  storage.mutableString.substring(with: target), styledText.sourceString
              )
        else { return false }
        let images = preservedImageMarkers(in: storage, range: target, textView: textView)
        // Undo restores attributes from the deleted range. Keep only markers owned by the
        // Find request currently applied to this editor so a closed or older search cannot
        // become a permanent decoration after the next presentation pass.
        var finds = EditorFindMatchHighlight.collect(in: storage, range: target)
        if let coordinator = textView.textDelegate as? MarkdownTextViewCoordinator {
            let generation = coordinator.appliedFindMatchHighlight?.generation
            finds.removeAll { $0.marker.generation != generation }
        }
        let sourceStyle = styledText.foldPlan == nil ? textView.defaultParagraphStyle : nil
        var didMutate = false
        textView.preservingPresentationState(in: storage) {
            didMutate = applyPayload(styledText, targetRange: target, sourceStyle: sourceStyle, to: storage)
            guard didMutate else { return }
            let imgAttr = WYSIWYGImagePresentationMarker.attribute
            for item in images where item.range.clamped(toLength: storage.length).length > 0 {
                storage.addAttribute(imgAttr, value: item.marker, range: item.range.clamped(toLength: storage.length))
            }
            EditorFindMatchHighlight.restore(finds, in: storage); storage.endEditing()
        }
        if let view = textView as? MarkdownSTTextView {
            view.replacePresentationSnapshot = styledText.foldPlan != nil
                ? .init(styledText: styledText, coordinator: view.textDelegate as? MarkdownTextViewCoordinator) : nil
        }
        invalidateChangedFoldLayoutIfNeeded(
            previousFoldPlan: previousFoldPlan, newFoldPlan: styledText.foldPlan,
            targetRange: target, didMutateAttributes: didMutate, in: textView
        )
        if didMutate { textView.needsDisplay = true }
        return true
    }

    private static func preservedImageMarkers(
        in storage: NSTextStorage, range: NSRange, textView: STTextView
    ) -> [(range: NSRange, marker: WYSIWYGImagePresentationMarker)] {
        let del = (textView as? MarkdownSTTextView)?.wysiwygZeroWidthContentStorageDelegate
        guard range.length > 0, let gen = del?.imagePresentationGeneration else { return [] }
        var images: [(range: NSRange, marker: WYSIWYGImagePresentationMarker)] = []
        storage.enumerateAttribute(WYSIWYGImagePresentationMarker.attribute, in: range) { val, sub, _ in
            if let mk = val as? WYSIWYGImagePresentationMarker, mk.generation == gen { images.append((sub, mk)) }
        }
        return images
    }

    private static func applyPayload(
        _ styled: HighlightedText, targetRange: NSRange, sourceStyle: NSParagraphStyle?, to storage: NSTextStorage
    ) -> Bool {
        var editing = false
        let write = { (attrs: [NSAttributedString.Key: Any], dest: NSRange) in
            var eff = NSRange(NSNotFound, 0)
            let cur = storage.attributes(at: dest.location, longestEffectiveRange: &eff, in: dest)
            guard eff != dest || !(cur as NSDictionary).isEqual(to: attrs) else { return }
            if !editing { storage.beginEditing(); editing = true }
            storage.setAttributes(attrs, range: dest)
        }
        switch styled.payload {
        case let .runs(res):
            for run in res.runs where run.range.length > 0 {
                let attrs = run.style.attributes(
                    theme: res.theme,
                    palette: res.palette,
                    defaultParagraphStyle: sourceStyle
                )
                write(attrs, NSRange(targetRange.location + run.range.location, run.range.length))
            }
        case let .attributed(attributed):
            let loc = styled.range.clamped(toLength: storage.length).location
            let incoming = NSMutableAttributedString(attributedString: NSAttributedString(attributed))
            if let plan = styled.foldPlan {
                let fold = WYSIWYGInlineFoldPresentation.self
                fold.applyFoldedDelimiterAttributes(plan: plan, visibleRange: styled.range, to: incoming)
            }
            incoming.enumerateAttributes(in: NSRange(0, incoming.length)) { raw, range, _ in
                var attrs = raw; if attrs[.paragraphStyle] == nil { attrs[.paragraphStyle] = sourceStyle }
                write(attrs, NSRange(loc + range.location, range.length))
            }
        }
        return editing
    }

    private static func invalidateChangedFoldLayoutIfNeeded(
        previousFoldPlan: WYSIWYGFoldPlan?, newFoldPlan: WYSIWYGFoldPlan?,
        targetRange: NSRange, didMutateAttributes: Bool, in textView: STTextView
    ) {
        guard let newFoldPlan else { return }
        let cm = textView.textContentManager
        let invalidate = { (range: NSRange) in
            if let tr = NSTextRange(range, in: cm) { textView.textLayoutManager.invalidateLayout(for: tr) }
        }
        guard let previousFoldPlan else { invalidate(targetRange); return }
        let inc = WYSIWYGInlineFoldPresentation.includes
        let active: (WYSIWYGFoldPlan) -> Set<NSRange> = { plan in
            let folds = plan.regions.filter { !$0.isRevealed && inc($0.kind, plan.linkFoldingEnabled) }
                .flatMap(\.foldRanges).map { NSIntersectionRange($0, targetRange) }.filter { $0.length > 0 }
            return Set(folds)
        }
        let diff = active(previousFoldPlan).symmetricDifference(active(newFoldPlan))
        let changed = diff.sorted { $0.location < $1.location }
        if changed.isEmpty { if didMutateAttributes { invalidate(targetRange) }; return }
        let len = textStorage(of: textView)?.length ?? 0
        changed.map { $0.clamped(toLength: len) }.filter { $0.length > 0 }.forEach(invalidate)
    }
}

@MainActor
extension STTextView {
    func preservingPresentationState(in storage: NSTextStorage, _ body: () -> Void) {
        let sel = selectedRange(), clip = enclosingScrollView?.contentView, origin = clip?.bounds.origin
        let mgr = undoManager, restoreUndo = mgr?.isUndoRegistrationEnabled == true
        if restoreUndo { mgr?.disableUndoRegistration() }
        defer {
            if restoreUndo { mgr?.enableUndoRegistration() }
            if selectedRange() != sel { textSelection = sel.clamped(toLength: storage.length) }
            if let clip, let origin, clip.bounds.origin != origin {
                clip.scroll(to: origin); enclosingScrollView?.reflectScrolledClipView(clip)
            }
        }
        body()
    }
}
