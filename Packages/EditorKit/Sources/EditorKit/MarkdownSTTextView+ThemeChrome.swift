import AppKit
import MarkdownCore
import STTextView

/// Holds a custom selection color against `STSelectionHighlightView` across appearance changes.
final class EditorSelectionTintLayer: CALayer {
    var enforcedColor: CGColor? {
        didSet { super.backgroundColor = enforcedColor ?? super.backgroundColor }
    }

    override var backgroundColor: CGColor? {
        get { super.backgroundColor }
        set { super.backgroundColor = enforcedColor ?? newValue }
    }
}

// MARK: - Selection Color & Theme Chrome

extension MarkdownSTTextView {
    func refreshEditorSelectionColor() {
        guard let color = editorSelectionColor, color != .selectedTextBackgroundColor else {
            removeEditorSelectionColorObserver()
            releaseCustomSelectionTint(in: self)
            enforcesCustomSelectionColor = false
            return
        }
        if editorSelectionColorObserver == nil {
            editorSelectionColorObserver = NotificationToken(NotificationCenter.default.addObserver(
                forName: STTextView.didChangeSelectionNotification, object: self, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self, self.selectedRange().length > 0 { self.refreshEditorSelectionColor() }
                }
            })
        }
        paintEditorSelectionColor(color)
        enforcesCustomSelectionColor = true
        selectionColorRefresh?.cancel()
        selectionColorRefresh = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, editorSelectionColor == color else { return }
            paintEditorSelectionColor(color)
        }
    }

    /// STTextView rebuilds selection overlays with the system color. Repaint those views only.
    func paintEditorSelectionColor(_ color: NSColor) {
        guard color != .selectedTextBackgroundColor, let container = editorSelectionContainer() else { return }
        for sub in container.subviews where String(describing: type(of: sub)) == "STSelectionHighlightView" {
            sub.wantsLayer = true
            let tint = (sub.layer as? EditorSelectionTintLayer) ?? {
                let layer = EditorSelectionTintLayer()
                layer.contentsScale = sub.window?.backingScaleFactor ?? sub.layer?.contentsScale ?? 2
                sub.layer = layer
                return layer
            }()
            var resolved = color.cgColor
            sub.effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color.cgColor }
            tint.enforcedColor = resolved
        }
    }

    func releaseCustomSelectionTint(in view: NSView) {
        if view === self {
            if let box = editorSelectionContainer() { releaseCustomSelectionTint(in: box) }
            return
        }
        if let tint = view.layer as? EditorSelectionTintLayer {
            tint.enforcedColor = nil
            let sys: NSColor = view.window?.isKeyWindow == true
                ? .selectedTextBackgroundColor : .unemphasizedSelectedTextBackgroundColor
            tint.backgroundColor = sys.cgColor
        }
        view.subviews.forEach(releaseCustomSelectionTint(in:))
    }

    func removeEditorSelectionColorObserver() {
        selectionColorRefresh?.cancel()
        selectionColorRefresh = nil
        editorSelectionColorObserver = nil
    }

    private func editorSelectionContainer() -> NSView? {
        if didResolveEditorSelectionContainer { return cachedEditorSelectionContainer }
        selectionHighlightTreeScans += 1
        var stack: [NSView] = [self], found: NSView?
        while let cur = stack.popLast() {
            if String(describing: type(of: cur)) == "STSelectionView" {
                found = cur
                break
            }
            stack.append(contentsOf: cur.subviews.reversed())
        }
        cachedEditorSelectionContainer = found
        didResolveEditorSelectionContainer = true
        return found
    }
}

// MARK: - Line-Number Gutter, Presentation Invalidation & Bounds-Checked Accessibility

extension MarkdownSTTextView {
    private static let lineNumberGutterPluginID = STPluginIdentifier("app.plainsong.lineNumberGutter")

    /// Shows the line-number gutter with `style`, or hides it for `nil`.
    ///
    /// Needs the `EditorScrollView` from `scrollableTextView(frame:)`, which tiles the
    /// gutter beside its clip view. Showing or hiding it changes the text width once, like
    /// any window resize.
    func setLineNumberGutterStyle(_ style: EditorLineNumberGutterView.Style?) {
        if showsLineNumbers { showsLineNumbers = false }
        guard let style else {
            guard let gutter = lineNumberGutter else { return }
            removePlugin(Self.lineNumberGutterPluginID)
            gutter.detach()
            lineNumberGutter = nil
            if let scroll = enclosingScrollView as? EditorScrollView, scroll.lineNumberGutter === gutter {
                scroll.lineNumberGutter = nil
            }
            return
        }
        if let lineNumberGutter {
            lineNumberGutter.update(style: style)
            return
        }
        guard let scroll = enclosingScrollView as? EditorScrollView, scroll.documentView === self else { return }
        let gutter = EditorLineNumberGutterView(textView: self, scrollView: scroll, style: style)
        lineNumberGutter = gutter
        scroll.lineNumberGutter = gutter
        addPlugin(LineNumberGutterLayoutPlugin(gutter: gutter), id: Self.lineNumberGutterPluginID)
    }

    func invalidatePresentationParagraphs(containing ranges: [NSRange]) {
        guard !ranges.isEmpty,
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString else { return }
        var seen: Set<NSRange> = []
        for range in ranges {
            let para = storage.paragraphRange(for: range.clamped(toLength: storage.length))
            guard seen.insert(para).inserted, let tr = NSTextRange(para, in: textContentManager) else { continue }
            textLayoutManager.invalidateLayout(for: tr)
        }
        needsDisplay = true
    }

    private var accessibilityDocLength: Int {
        (textContentManager as? NSTextContentStorage)?.textStorage?.length
            ?? NSRange(textContentManager.documentRange, in: textContentManager).length
    }

    /// Ignores a selected-text range that does not lie inside the document, as `NSTextView`
    /// does: AppKit leaves the selection unchanged for `{NSNotFound, 0}`, a location past the
    /// end, or a length that runs past the end. STTextView 2.4.1 calls `assertionFailure()`
    /// when it cannot convert such a range, so an assistive client that set
    /// `AXSelectedTextRange` to `{NSNotFound, 0}` (computer use does this for a click to the
    /// right of the last line) trapped Debug builds; Release builds already returned without
    /// a change.
    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        if range.fits(inUTF16Length: accessibilityDocLength) { super.setAccessibilitySelectedTextRange(range) }
    }

    /// STTextView replaces the whole text without an Undo step, so the earlier steps would then
    /// edit the new text at offsets of the old one. Here it is one edit that Undo takes back.
    override func setAccessibilityValue(_ value: Any?) {
        guard let string = value as? String, canPerformDirectEdit else { return }
        if hasMultipleTextRanges { textSelection = NSRange(0, 0) }
        performDirectEdit { replaceCharacters(in: textContentManager.documentRange, with: string) }
    }

    override func accessibilityString(for range: NSRange) -> String? {
        guard range.fits(inUTF16Length: accessibilityDocLength) else { return nil }
        return range.length > 0 ? super.accessibilityString(for: range) : ""
    }

    /// Returns nil for a range that does not lie inside the document and for an empty range,
    /// as `NSTextView` does.
    override func accessibilityAttributedString(for range: NSRange) -> NSAttributedString? {
        guard range.fits(inUTF16Length: accessibilityDocLength), range.length > 0 else { return nil }
        return super.accessibilityAttributedString(for: range)
    }

    override func accessibilitySelectedText() -> String? {
        guard wysiwygZeroWidthContentStorageDelegate != nil,
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString
        else { return super.accessibilitySelectedText() }
        return textLayoutManager.textSelections.flatMap(\.textRanges).filter { !$0.isEmpty }
            .map { NSRange($0, in: textContentManager).clamped(toLength: storage.length) }
            .sorted { $0.location < $1.location }.map { storage.substring(with: $0) }.joined(separator: "\n")
    }
}

/// STTextView reports each converged viewport layout once, including layouts TextKit's
/// viewport controller runs on its own.
private struct LineNumberGutterLayoutPlugin: STPlugin {
    weak var gutter: EditorLineNumberGutterView?
    func setUp(context: any Context) {
        context.events.onDidLayoutViewport { [weak gutter] _ in gutter?.textViewDidLayoutViewport() }
    }
}

// MARK: - WYSIWYG Caret Snap & Composed Character Movement

/// Caret edge-snapping for the non-user-facing WYSIWYG development hook.
///
/// When a *collapsed* caret would rest strictly inside a folded (zero-width) delimiter
/// run, it is relocated to that run's edge so it never visually sits on hidden
/// delimiters. Selection ranges are never clamped — only the caret rest position moves,
/// so a selection may still span raw delimiter offsets and copy stays exact raw Markdown.
enum WYSIWYGCaretSnap {
    enum Direction { case forward, backward, nearest }

    /// Returns `offset` unchanged unless it is strictly interior to one of
    /// `foldedDelimiterRanges`, in which case it snaps to that run's edge per `direction`.
    static func snap(offset: Int, foldedDelimiterRanges: [NSRange], preferring direction: Direction) -> Int {
        for range in foldedDelimiterRanges where offset > range.location && offset < NSMaxRange(range) {
            switch direction {
            case .forward: return NSMaxRange(range)
            case .backward: return range.location
            case .nearest:
                return (offset - range.location) <= (NSMaxRange(range) - offset) ? range.location : NSMaxRange(range)
            }
        }
        return offset
    }
}

extension MarkdownSTTextView {
    /// Snaps a collapsed-caret offset out of any folded delimiter interior, reading the
    /// live fold attributes so it reflects exactly what is currently hidden. Used by the
    /// non-user-facing WYSIWYG hook for keyboard arrow and pointer click rest positions.
    func wysiwygSnappedCaretOffset(_ offset: Int, preferring direction: WYSIWYGCaretSnap.Direction) -> Int {
        if let img = wysiwygImageRange(at: offset, interiorOnly: true) {
            return WYSIWYGCaretSnap.snap(offset: offset, foldedDelimiterRanges: [img], preferring: direction)
        }
        if let mk = wysiwygTableRowMarker(at: offset), mk.kind != .delimiter {
            let snapped = WYSIWYGTableRowCaretSnap.snap(
                offset: offset, rowRange: mk.rowRange, contentRanges: mk.contentRanges,
                tabOffsets: mk.tabOffsets, preferring: direction
            )
            if snapped != offset { return snapped }
        }
        guard let folded = wysiwygFoldedDelimiterRange(containingInterior: offset) else { return offset }
        return WYSIWYGCaretSnap.snap(offset: offset, foldedDelimiterRanges: [folded], preferring: direction)
    }

    /// The folded delimiter run that strictly contains `offset` in its interior, or `nil`
    /// when `offset` sits at a run edge, in visible content, or folding is disabled.
    func wysiwygFoldedDelimiterRange(containingInterior offset: Int) -> NSRange? {
        guard wysiwygZeroWidthContentStorageDelegate != nil,
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage,
              offset > 0, offset < storage.length else { return nil }
        var eff = NSRange(0, 0)
        let key = WYSIWYGInlineFoldPresentation.foldedDelimiterAttribute
        let val = storage.attribute(key, at: offset - 1, longestEffectiveRange: &eff, in: NSRange(0, storage.length))
        return (val as? Bool) == true && offset < NSMaxRange(eff) ? eff : nil
    }

    func applyWYSIWYGComposedCharacterMovement(delta: Int, extending: Bool) -> Bool {
        guard wysiwygZeroWidthContentStorageDelegate != nil, !hasMarkedText(),
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString
        else { return false }
        let boundary = { (off: Int) -> Int in
            let pos = min(max(off, 0), storage.length)
            if delta < 0 { return pos > 0 ? storage.rangeOfComposedCharacterSequence(at: pos - 1).location : 0 }
            return pos < storage.length ? NSMaxRange(storage.rangeOfComposedCharacterSequence(at: pos)) : storage.length
        }
        let sel = selectedRange().clamped(toLength: storage.length)
        if extending {
            guard let prev = currentWYSIWYGSelectionExtension() else { return false }
            setWYSIWYGSelection(anchor: prev.anchor, activeEnd: boundary(prev.activeEnd))
        } else {
            let base = delta < 0 ? sel.location : NSMaxRange(sel), moved = sel.length > 0 ? base : boundary(base)
            textSelection = NSRange(wysiwygSnappedCaretOffset(moved, preferring: delta < 0 ? .backward : .forward), 0)
        }
        return true
    }

    func currentWYSIWYGSelectionExtension() -> (anchor: Int, activeEnd: Int)? {
        guard let sel = textLayoutManager.textSelections.last, let range = sel.textRanges.last else { return nil }
        let doc = textContentManager.documentRange.location
        let lo = textContentManager.offset(from: doc, to: range.location)
        let hi = textContentManager.offset(from: doc, to: range.endLocation)
        return sel.affinity == .upstream ? (hi, lo) : (lo, hi)
    }

    func setWYSIWYGSelection(anchor: Int, activeEnd: Int) {
        guard isSelectable else { return }
        if anchor == activeEnd {
            textSelection = NSRange(anchor, 0)
            return
        }
        let doc = textContentManager.documentRange.location
        guard let lo = textContentManager.location(doc, offsetBy: min(anchor, activeEnd)),
              let hi = textContentManager.location(doc, offsetBy: max(anchor, activeEnd)),
              let range = NSTextRange(location: lo, end: hi) else { return }
        let affinity: NSTextSelection.Affinity = activeEnd < anchor ? .upstream : .downstream
        textLayoutManager.textSelections = [NSTextSelection(range: range, affinity: affinity, granularity: .character)]
        needsLayout = true
    }
}
