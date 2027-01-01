import AppKit
import MarkdownCore
import STTextView

@MainActor
extension MarkdownTextView {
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
        let finds = EditorFindMatchHighlight.collect(in: storage, range: target)
        // setAttributes would drop the source line height, shrinking rows above the
        // viewport and leaving the saved scroll origin past EOF. Folded presentations
        // manage their own paragraph geometry (including image projections).
        let sourceStyle = styledText.foldPlan == nil ? textView.defaultParagraphStyle : nil
        var didMutate = false
        textView.preservingPresentationState(in: storage) {
            didMutate = applyPayload(styledText, targetRange: target, sourceStyle: sourceStyle, to: storage)
            guard didMutate else { return }
            let imgAttr = WYSIWYGImagePresentationMarker.attribute
            for item in images where item.range.clamped(toLength: storage.length).length > 0 {
                storage.addAttribute(imgAttr, value: item.marker, range: item.range.clamped(toLength: storage.length))
            }
            EditorFindMatchHighlight.restore(finds, in: storage)
            storage.endEditing()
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
            if !editing {
                storage.beginEditing()
                editing = true
            }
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
                var attrs = raw
                if attrs[.paragraphStyle] == nil { attrs[.paragraphStyle] = sourceStyle }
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
        guard let previousFoldPlan else {
            invalidate(targetRange)
            return
        }
        let inc = WYSIWYGInlineFoldPresentation.includes
        let active: (WYSIWYGFoldPlan) -> Set<NSRange> = { plan in
            let folds = plan.regions.filter { !$0.isRevealed && inc($0.kind, plan.linkFoldingEnabled) }
                .flatMap(\.foldRanges).map { NSIntersectionRange($0, targetRange) }.filter { $0.length > 0 }
            return Set(folds)
        }
        let diff = active(previousFoldPlan).symmetricDifference(active(newFoldPlan))
        let changed = diff.sorted { $0.location < $1.location }
        if changed.isEmpty {
            if didMutateAttributes { invalidate(targetRange) }
            return
        }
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
                clip.scroll(to: origin)
                enclosingScrollView?.reflectScrolledClipView(clip)
            }
        }
        body()
    }
}
