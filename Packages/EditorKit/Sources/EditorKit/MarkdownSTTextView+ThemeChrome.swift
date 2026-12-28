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
            releaseCustomSelectionTint(in: self); enforcesCustomSelectionColor = false; return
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
        paintEditorSelectionColor(color); enforcesCustomSelectionColor = true
        selectionColorRefresh?.cancel()
        selectionColorRefresh = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, editorSelectionColor == color else { return }
            paintEditorSelectionColor(color)
        }
    }

    func paintEditorSelectionColor(_ color: NSColor) {
        guard color != .selectedTextBackgroundColor, let container = editorSelectionContainer() else { return }
        for sub in container.subviews where String(describing: type(of: sub)) == "STSelectionHighlightView" {
            sub.wantsLayer = true
            let tint = (sub.layer as? EditorSelectionTintLayer) ?? {
                let layer = EditorSelectionTintLayer()
                layer.contentsScale = sub.window?.backingScaleFactor ?? sub.layer?.contentsScale ?? 2
                sub.layer = layer; return layer
            }()
            var resolved = color.cgColor
            sub.effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color.cgColor }
            tint.enforcedColor = resolved
        }
    }

    func releaseCustomSelectionTint(in view: NSView) {
        if view === self { if let box = editorSelectionContainer() { releaseCustomSelectionTint(in: box) }; return }
        if let tint = view.layer as? EditorSelectionTintLayer {
            tint.enforcedColor = nil
            let sys: NSColor = view.window?.isKeyWindow == true
                ? .selectedTextBackgroundColor : .unemphasizedSelectedTextBackgroundColor
            tint.backgroundColor = sys.cgColor
        }
        view.subviews.forEach(releaseCustomSelectionTint(in:))
    }

    func removeEditorSelectionColorObserver() {
        selectionColorRefresh?.cancel(); selectionColorRefresh = nil; editorSelectionColorObserver = nil
    }

    private func editorSelectionContainer() -> NSView? {
        if didResolveEditorSelectionContainer { return cachedEditorSelectionContainer }
        selectionHighlightTreeScans += 1
        var stack: [NSView] = [self], found: NSView?
        while let cur = stack.popLast() {
            if String(describing: type(of: cur)) == "STSelectionView" { found = cur; break }
            stack.append(contentsOf: cur.subviews.reversed())
        }
        cachedEditorSelectionContainer = found; didResolveEditorSelectionContainer = true; return found
    }
}

// MARK: - Line-Number Gutter, Presentation Invalidation & Bounds-Checked Accessibility

extension MarkdownSTTextView {
    private static let lineNumberGutterPluginID = STPluginIdentifier("app.plainsong.lineNumberGutter")

    func setLineNumberGutterStyle(_ style: EditorLineNumberGutterView.Style?) {
        if showsLineNumbers { showsLineNumbers = false }
        guard let style else {
            guard let gutter = lineNumberGutter else { return }
            removePlugin(Self.lineNumberGutterPluginID); gutter.detach(); lineNumberGutter = nil
            if let scroll = enclosingScrollView as? EditorScrollView, scroll.lineNumberGutter === gutter {
                scroll.lineNumberGutter = nil
            }
            return
        }
        if let lineNumberGutter { lineNumberGutter.update(style: style); return }
        guard let scroll = enclosingScrollView as? EditorScrollView, scroll.documentView === self else { return }
        let gutter = EditorLineNumberGutterView(textView: self, scrollView: scroll, style: style)
        lineNumberGutter = gutter; scroll.lineNumberGutter = gutter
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

    override func setAccessibilitySelectedTextRange(_ range: NSRange) {
        if range.fits(inUTF16Length: accessibilityDocLength) { super.setAccessibilitySelectedTextRange(range) }
    }

    override func accessibilityString(for range: NSRange) -> String? {
        guard range.fits(inUTF16Length: accessibilityDocLength) else { return nil }
        return range.length > 0 ? super.accessibilityString(for: range) : ""
    }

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

private struct LineNumberGutterLayoutPlugin: STPlugin {
    weak var gutter: EditorLineNumberGutterView?
    func setUp(context: any Context) {
        context.events.onDidLayoutViewport { [weak gutter] _ in gutter?.textViewDidLayoutViewport() }
    }
}

// MARK: - WYSIWYG Caret Snap & Composed Character Movement

enum WYSIWYGCaretSnap {
    enum Direction { case forward, backward, nearest }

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
        if anchor == activeEnd { textSelection = NSRange(anchor, 0); return }
        let doc = textContentManager.documentRange.location
        guard let lo = textContentManager.location(doc, offsetBy: min(anchor, activeEnd)),
              let hi = textContentManager.location(doc, offsetBy: max(anchor, activeEnd)),
              let range = NSTextRange(location: lo, end: hi) else { return }
        let affinity: NSTextSelection.Affinity = activeEnd < anchor ? .upstream : .downstream
        textLayoutManager.textSelections = [NSTextSelection(range: range, affinity: affinity, granularity: .character)]
        needsLayout = true
    }
}
