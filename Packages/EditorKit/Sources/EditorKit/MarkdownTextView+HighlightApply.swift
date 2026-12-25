import AppKit
import MarkdownCore
import STTextView

@MainActor
extension MarkdownTextView {
    /// Applies highlight attributes in place without bridging through `AttributedString` on
    /// production runs, preserving active image projections and find-match decorations.
    static func applyHighlightedTextPreservingPresentationMarkers(
        _ styledText: HighlightedText,
        to textView: STTextView,
        previousFoldPlan: WYSIWYGFoldPlan? = nil
    ) -> Bool {
        guard !textView.hasMarkedText(),
              let textStorage = textStorage(of: textView)
        else { return false }

        let targetRange = styledText.range.clamped(toLength: textStorage.length)
        let incomingLength = incomingUTF16Length(of: styledText)
        guard targetRange.length == incomingLength else { return false }

        if incomingLength > 0 {
            let currentSlice = textStorage.mutableString.substring(with: targetRange)
            guard ExactSourceText.matches(currentSlice, styledText.sourceString) else { return false }
        }

        let selectedRange = textView.selectedRange()
        let clipView = textView.enclosingScrollView?.contentView
        let visibleOrigin = clipView?.bounds.origin
        let undoManager = textView.undoManager
        let restoreUndo = undoManager?.isUndoRegistrationEnabled == true
        if restoreUndo { undoManager?.disableUndoRegistration() }
        defer {
            if restoreUndo { undoManager?.enableUndoRegistration() }
            if textView.selectedRange() != selectedRange {
                textView.textSelection = selectedRange.clamped(toLength: textStorage.length)
            }
            if let clipView, let visibleOrigin, clipView.bounds.origin != visibleOrigin {
                clipView.scroll(to: visibleOrigin)
                textView.enclosingScrollView?.reflectScrolledClipView(clipView)
            }
        }

        let imageGeneration = (textView as? MarkdownSTTextView)?
            .wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration
        let preservedImages = collectImagePresentationMarkers(
            in: textStorage, range: targetRange, generation: imageGeneration
        )
        let preservedFinds = EditorFindMatchHighlight.collect(in: textStorage, range: targetRange)
        let sourceStyle = styledText.foldPlan == nil ? textView.defaultParagraphStyle : nil

        let didMutateAttributes = applyPayload(
            styledText,
            targetRange: targetRange,
            sourceStyle: sourceStyle,
            preservedImages: preservedImages,
            preservedFinds: preservedFinds,
            to: textStorage
        )
        updateReplacePresentationSnapshot(styledText, on: textView)
        invalidateChangedFoldLayoutIfNeeded(
            previousFoldPlan: previousFoldPlan,
            newFoldPlan: styledText.foldPlan,
            targetRange: targetRange,
            didMutateAttributes: didMutateAttributes,
            in: textView
        )
        if didMutateAttributes { textView.needsDisplay = true }
        return true
    }

    private static func incomingUTF16Length(of styledText: HighlightedText) -> Int {
        switch styledText.payload {
        case let .runs(result): (result.sourceFragment as NSString).length
        case let .attributed(attributed): NSAttributedString(attributed).length
        }
    }

    private static func applyPayload(
        _ styledText: HighlightedText,
        targetRange: NSRange,
        sourceStyle: NSParagraphStyle?,
        preservedImages: [(range: NSRange, marker: WYSIWYGImagePresentationMarker)],
        preservedFinds: [(range: NSRange, marker: EditorFindMatchHighlightMarker)],
        to textStorage: NSTextStorage
    ) -> Bool {
        var didBeginEditing = false
        let ensureEditing: () -> Void = {
            if !didBeginEditing {
                textStorage.beginEditing()
                didBeginEditing = true
            }
        }
        switch styledText.payload {
        case let .runs(result):
            for run in result.runs where run.range.length > 0 {
                let destination = NSRange(location: targetRange.location + run.range.location, length: run.range.length)
                let attrs = run.style.attributes(
                    theme: result.theme, palette: result.palette, defaultParagraphStyle: sourceStyle
                )
                guard !hasExactAttributes(attrs, in: destination, of: textStorage) else { continue }
                ensureEditing()
                textStorage.setAttributes(attrs, range: destination)
            }
        case let .attributed(attributed):
            let incoming = NSMutableAttributedString(attributedString: NSAttributedString(attributed))
            if let foldPlan = styledText.foldPlan {
                WYSIWYGInlineFoldPresentation.applyFoldedDelimiterAttributes(
                    plan: foldPlan, visibleRange: styledText.range, to: incoming
                )
            }
            incoming.enumerateAttributes(in: NSRange(location: 0, length: incoming.length)) { rawAttrs, range, _ in
                let destination = NSRange(location: targetRange.location + range.location, length: range.length)
                var attrs = rawAttrs
                if let sourceStyle, attrs[.paragraphStyle] == nil { attrs[.paragraphStyle] = sourceStyle }
                guard !hasExactAttributes(attrs, in: destination, of: textStorage) else { return }
                ensureEditing()
                textStorage.setAttributes(attrs, range: destination)
            }
        }
        guard didBeginEditing else { return false }
        if !preservedImages.isEmpty { restoreImagePresentationMarkers(preservedImages, in: textStorage) }
        if !preservedFinds.isEmpty { EditorFindMatchHighlight.restore(preservedFinds, in: textStorage) }
        textStorage.endEditing()
        return true
    }

    private static func updateReplacePresentationSnapshot(_ styledText: HighlightedText, on textView: STTextView) {
        guard let view = textView as? MarkdownSTTextView else { return }
        if styledText.foldPlan != nil {
            view.replacePresentationSnapshot = EditorReplacePresentationSnapshot(
                styledText: styledText,
                coordinator: view.textDelegate as? MarkdownTextViewCoordinator
            )
        } else {
            view.replacePresentationSnapshot = nil
        }
    }

    private static func invalidateChangedFoldLayoutIfNeeded(
        previousFoldPlan: WYSIWYGFoldPlan?,
        newFoldPlan: WYSIWYGFoldPlan?,
        targetRange: NSRange,
        didMutateAttributes: Bool,
        in textView: STTextView
    ) {
        guard let newFoldPlan else { return }
        let contentManager = textView.textContentManager
        guard let previousFoldPlan else {
            if let textRange = NSTextRange(targetRange, in: contentManager) {
                textView.textLayoutManager.invalidateLayout(for: textRange)
            }
            return
        }
        let changedRanges = changedFoldRanges(
            from: previousFoldPlan, to: newFoldPlan, clippedTo: targetRange
        )
        if changedRanges.isEmpty {
            if didMutateAttributes, let textRange = NSTextRange(targetRange, in: contentManager) {
                textView.textLayoutManager.invalidateLayout(for: textRange)
            }
            return
        }
        let storageLength = textStorage(of: textView)?.length ?? 0
        for range in changedRanges {
            let clamped = range.clamped(toLength: storageLength)
            if clamped.length > 0, let textRange = NSTextRange(clamped, in: contentManager) {
                textView.textLayoutManager.invalidateLayout(for: textRange)
            }
        }
    }

    private static func changedFoldRanges(
        from previous: WYSIWYGFoldPlan,
        to current: WYSIWYGFoldPlan,
        clippedTo targetRange: NSRange
    ) -> [NSRange] {
        let oldFolded = Set(activeFoldRanges(in: previous, clippedTo: targetRange))
        let newFolded = Set(activeFoldRanges(in: current, clippedTo: targetRange))
        return Array(oldFolded.symmetricDifference(newFolded)).sorted { $0.location < $1.location }
    }

    private static func activeFoldRanges(in plan: WYSIWYGFoldPlan, clippedTo targetRange: NSRange) -> [NSRange] {
        var ranges: [NSRange] = []
        for region in plan.regions
            where !region.isRevealed
            && WYSIWYGInlineFoldPresentation.includes(region.kind, linkFoldingEnabled: plan.linkFoldingEnabled)
        {
            for foldRange in region.foldRanges {
                let clipped = NSIntersectionRange(foldRange, targetRange)
                if clipped.length > 0 { ranges.append(clipped) }
            }
        }
        return ranges
    }

    private static func hasExactAttributes(
        _ attributes: [NSAttributedString.Key: Any],
        in range: NSRange,
        of textStorage: NSTextStorage
    ) -> Bool {
        var effectiveRange = NSRange(location: NSNotFound, length: 0)
        let existing = textStorage.attributes(at: range.location, longestEffectiveRange: &effectiveRange, in: range)
        return effectiveRange == range && (existing as NSDictionary).isEqual(to: attributes)
    }

    private static func collectImagePresentationMarkers(
        in textStorage: NSTextStorage,
        range: NSRange,
        generation: UInt64?
    ) -> [(range: NSRange, marker: WYSIWYGImagePresentationMarker)] {
        var preserved: [(range: NSRange, marker: WYSIWYGImagePresentationMarker)] = []
        guard range.length > 0, let generation else { return preserved }
        textStorage.enumerateAttribute(WYSIWYGImagePresentationMarker.attribute, in: range) { value, attrRange, _ in
            guard let marker = value as? WYSIWYGImagePresentationMarker, marker.generation == generation else { return }
            preserved.append((attrRange, marker))
        }
        return preserved
    }

    private static func restoreImagePresentationMarkers(
        _ markers: [(range: NSRange, marker: WYSIWYGImagePresentationMarker)],
        in textStorage: NSTextStorage
    ) {
        for preserved in markers {
            let clamped = preserved.range.clamped(toLength: textStorage.length)
            guard clamped.length > 0 else { continue }
            textStorage.addAttribute(WYSIWYGImagePresentationMarker.attribute, value: preserved.marker, range: clamped)
        }
    }
}
