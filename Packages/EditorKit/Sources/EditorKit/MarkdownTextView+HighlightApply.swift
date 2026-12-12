import AppKit
import MarkdownCore
import STTextView

@MainActor
extension MarkdownTextView {
    /// Applies highlight attributes while preserving presentation markers that this pass must
    /// not own: image projections (so a visible-range recompute does not force a full
    /// image-marker rewrite every keystroke) and find-match decoration (docs/editor-find-gates.md
    /// F8 — `setAttributes` below replaces the whole attribute dictionary, so anything not
    /// collected and restored here is silently wiped on the next recompute).
    static func applyHighlightedTextPreservingPresentationMarkers(
        _ styledText: HighlightedText,
        to textView: STTextView
    ) -> Bool {
        guard
            !textView.hasMarkedText(),
            let textStorage = textStorage(of: textView)
        else {
            return false
        }

        let targetRange = styledText.range.clamped(toLength: textStorage.length)
        guard let incoming = validatedHighlight(styledText, for: targetRange, in: textStorage) else { return false }

        let selectedRange = textView.selectedRange()
        let clipView = textView.enclosingScrollView?.contentView
        let visibleOrigin = clipView?.bounds.origin
        let undoManager = textView.undoManager
        let shouldRestoreUndoRegistration = undoManager?.isUndoRegistrationEnabled == true
        if shouldRestoreUndoRegistration {
            undoManager?.disableUndoRegistration()
        }
        defer {
            if shouldRestoreUndoRegistration {
                undoManager?.enableUndoRegistration()
            }
            if textView.selectedRange() != selectedRange {
                textView.textSelection = selectedRange.clamped(toLength: textStorage.length)
            }
            if let clipView, let visibleOrigin {
                clipView.scroll(to: visibleOrigin)
                textView.enclosingScrollView?.reflectScrolledClipView(clipView)
            }
        }

        applyAttributes(incoming, to: targetRange, in: textStorage, textView: textView)
        if let view = textView as? MarkdownSTTextView, styledText.foldPlan != nil {
            view.replacePresentationSnapshot = EditorReplacePresentationSnapshot(
                styledText: styledText,
                coordinator: view.textDelegate as? MarkdownTextViewCoordinator
            )
        } else if let view = textView as? MarkdownSTTextView {
            view.replacePresentationSnapshot = nil
        }
        if styledText.foldPlan != nil,
           let textRange = NSTextRange(targetRange, in: textView.textContentManager)
        {
            textView.textLayoutManager.invalidateLayout(for: textRange)
        }
        textView.needsDisplay = true
        return true
    }

    private static func validatedHighlight(
        _ styledText: HighlightedText,
        for targetRange: NSRange,
        in textStorage: NSTextStorage
    ) -> NSAttributedString? {
        let incoming = NSMutableAttributedString(attributedString: NSAttributedString(styledText.text))
        if let foldPlan = styledText.foldPlan {
            WYSIWYGInlineFoldPresentation.applyFoldedDelimiterAttributes(
                plan: foldPlan,
                visibleRange: styledText.range,
                to: incoming
            )
        }
        guard targetRange.length == incoming.length else { return nil }

        if incoming.length > 0 {
            // Exact code units: `==` on these bridged strings would normalize both, slowly,
            // and accept canonically equivalent text that is not the highlighted source.
            let currentText = (textStorage.string as NSString).substring(with: targetRange)
            guard ExactSourceText.matches(currentText, incoming.string) else {
                return nil
            }
        }
        return incoming
    }

    private static func applyAttributes(
        _ incoming: NSAttributedString,
        to targetRange: NSRange,
        in textStorage: NSTextStorage,
        textView: STTextView
    ) {
        let preservedImageMarkers = collectImagePresentationMarkers(
            in: textStorage,
            range: targetRange,
            generation: (textView as? MarkdownSTTextView)?
                .wysiwygZeroWidthContentStorageDelegate?.imagePresentationGeneration
        )
        let preservedFindHighlights = EditorFindMatchHighlight.collect(
            in: textStorage,
            range: targetRange
        )

        textStorage.beginEditing()
        incoming.enumerateAttributes(
            in: NSRange(location: 0, length: incoming.length)
        ) { attributes, range, _ in
            let destinationRange = NSRange(
                location: targetRange.location + range.location,
                length: range.length
            )
            if let changed = changedAttributeRange(attributes, in: destinationRange, of: textStorage) {
                textStorage.setAttributes(attributes, range: changed)
            }
        }
        restoreImagePresentationMarkers(preservedImageMarkers, in: textStorage)
        EditorFindMatchHighlight.restore(preservedFindHighlights, in: textStorage)
        textStorage.endEditing()
    }

    /// One syntax run can span many paragraphs. Rewriting an unchanged prefix or suffix
    /// makes TextKit lay it out again, for example when a heading becomes plain text.
    /// A single storage edit already coalesces changes between the two differing edges.
    private static func changedAttributeRange(
        _ attributes: [NSAttributedString.Key: Any],
        in range: NSRange,
        of textStorage: NSTextStorage
    ) -> NSRange? {
        var first = NSRange()
        let leading = textStorage.attributes(at: range.location, longestEffectiveRange: &first, in: range)
        let matchesStart = (leading as NSDictionary).isEqual(to: attributes)
        if first == range { return matchesStart ? nil : range }

        // Without an explicit font, NSTextStorage may fix missing fonts differently
        // depending on the edited range. Syntax highlighting always supplies one.
        guard attributes[.font] != nil else { return range }
        var last = NSRange()
        let trailing = textStorage.attributes(at: NSMaxRange(range) - 1, longestEffectiveRange: &last, in: range)
        let start = matchesStart ? NSMaxRange(first) : range.location
        let end = (trailing as NSDictionary).isEqual(to: attributes) ? last.location : NSMaxRange(range)
        return start < end ? NSRange(location: start, length: end - start) : nil
    }

    /// Only markers of the generation being presented are kept. A marker of an earlier
    /// source is never drawn and its controller no longer tracks it, so restoring it would
    /// keep it, and its thumbnail, on those characters for good.
    private static func collectImagePresentationMarkers(
        in textStorage: NSTextStorage,
        range: NSRange,
        generation: UInt64?
    ) -> [(range: NSRange, marker: WYSIWYGImagePresentationMarker)] {
        var preserved: [(range: NSRange, marker: WYSIWYGImagePresentationMarker)] = []
        guard range.length > 0 else {
            return preserved
        }
        textStorage.enumerateAttribute(
            WYSIWYGImagePresentationMarker.attribute,
            in: range
        ) { value, attributeRange, _ in
            guard let marker = value as? WYSIWYGImagePresentationMarker,
                  marker.generation == generation
            else {
                return
            }
            preserved.append((attributeRange, marker))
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
            textStorage.addAttribute(
                WYSIWYGImagePresentationMarker.attribute,
                value: preserved.marker,
                range: clamped
            )
        }
    }
}
