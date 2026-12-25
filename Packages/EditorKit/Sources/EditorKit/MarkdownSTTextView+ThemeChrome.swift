import AppKit
import STTextView

/// Holds a custom selection color against `STSelectionHighlightView`, which
/// otherwise writes the system selection color into its layer on appearance changes.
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
        guard let editorSelectionColor, editorSelectionColor != .selectedTextBackgroundColor else {
            selectionColorRefresh?.cancel()
            selectionColorRefresh = nil
            removeEditorSelectionColorObserver()
            releaseCustomSelectionTint(in: self)
            enforcesCustomSelectionColor = false
            return
        }
        installEditorSelectionColorObserverIfNeeded()
        paintEditorSelectionColor(editorSelectionColor)
        enforcesCustomSelectionColor = true
        selectionColorRefresh?.cancel()
        let color = editorSelectionColor
        selectionColorRefresh = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self, self.editorSelectionColor == color else { return }
            paintEditorSelectionColor(color)
        }
    }

    func paintEditorSelectionColor(_ color: NSColor) {
        guard color != .selectedTextBackgroundColor, let container = editorSelectionContainer() else { return }
        for subview in container.subviews where String(describing: type(of: subview)) == "STSelectionHighlightView" {
            enforceSelectionColor(color, on: subview)
        }
    }

    func releaseCustomSelectionTint(in view: NSView) {
        if view === self {
            guard let container = editorSelectionContainer() else { return }
            releaseCustomSelectionTint(in: container)
            return
        }
        if let tint = view.layer as? EditorSelectionTintLayer {
            tint.enforcedColor = nil
            let system = view.window?.isKeyWindow == true
                ? NSColor.selectedTextBackgroundColor
                : NSColor.unemphasizedSelectedTextBackgroundColor
            tint.backgroundColor = system.cgColor
        }
        for subview in view.subviews {
            releaseCustomSelectionTint(in: subview)
        }
    }

    func removeEditorSelectionColorObserver() {
        selectionColorRefresh?.cancel()
        selectionColorRefresh = nil
        editorSelectionColorObserver = nil
    }

    private func installEditorSelectionColorObserverIfNeeded() {
        guard editorSelectionColorObserver == nil else { return }
        editorSelectionColorObserver = NotificationToken(NotificationCenter.default.addObserver(
            forName: STTextView.didChangeSelectionNotification, object: self, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.selectedRange().length > 0 else { return }
                self.refreshEditorSelectionColor()
            }
        })
    }

    private func editorSelectionContainer() -> NSView? {
        if didResolveEditorSelectionContainer { return cachedEditorSelectionContainer }
        selectionHighlightTreeScans += 1
        let found = findEditorSelectionContainer(in: self)
        cachedEditorSelectionContainer = found
        didResolveEditorSelectionContainer = true
        return found
    }

    private func findEditorSelectionContainer(in view: NSView) -> NSView? {
        if String(describing: type(of: view)) == "STSelectionView" { return view }
        for subview in view.subviews {
            if let found = findEditorSelectionContainer(in: subview) { return found }
        }
        return nil
    }

    private func enforceSelectionColor(_ color: NSColor, on view: NSView) {
        view.wantsLayer = true
        let tint: EditorSelectionTintLayer
        if let existing = view.layer as? EditorSelectionTintLayer {
            tint = existing
        } else {
            tint = EditorSelectionTintLayer()
            tint.contentsScale = view.window?.backingScaleFactor ?? view.layer?.contentsScale ?? 2
            view.layer = tint
        }
        var resolved = color.cgColor
        view.effectiveAppearance.performAsCurrentDrawingAppearance { resolved = color.cgColor }
        tint.enforcedColor = resolved
    }
}

// MARK: - Line-Number Gutter & Presentation Mutations

extension MarkdownSTTextView {
    private static let lineNumberGutterPluginID = STPluginIdentifier("app.plainsong.lineNumberGutter")

    func setLineNumberGutterStyle(_ style: EditorLineNumberGutterView.Style?) {
        if showsLineNumbers { showsLineNumbers = false }
        guard let style else {
            removeLineNumberGutter()
            return
        }
        if let lineNumberGutter {
            lineNumberGutter.update(style: style)
            return
        }
        guard let scrollView = enclosingScrollView as? EditorScrollView,
              scrollView.documentView === self else { return }
        let gutter = EditorLineNumberGutterView(textView: self, scrollView: scrollView, style: style)
        lineNumberGutter = gutter
        scrollView.lineNumberGutter = gutter
        addPlugin(LineNumberGutterLayoutPlugin(gutter: gutter), id: Self.lineNumberGutterPluginID)
    }

    private func removeLineNumberGutter() {
        guard let gutter = lineNumberGutter else { return }
        removePlugin(Self.lineNumberGutterPluginID)
        gutter.detach()
        lineNumberGutter = nil
        if let scrollView = enclosingScrollView as? EditorScrollView, scrollView.lineNumberGutter === gutter {
            scrollView.lineNumberGutter = nil
        }
    }

    func performPresentationAttributeMutation(in textStorage: NSTextStorage, _ mutation: () -> Void) {
        let originalSelection = selectedRange()
        let clipView = enclosingScrollView?.contentView
        let visibleOrigin = clipView?.bounds.origin
        let manager = undoManager
        let restoresUndo = manager?.isUndoRegistrationEnabled == true
        if restoresUndo { manager?.disableUndoRegistration() }
        mutation()
        if restoresUndo { manager?.enableUndoRegistration() }
        if selectedRange() != originalSelection {
            textSelection = originalSelection.clamped(toLength: textStorage.length)
        }
        if let clipView, let visibleOrigin, clipView.bounds.origin != visibleOrigin {
            clipView.scroll(to: visibleOrigin)
            enclosingScrollView?.reflectScrolledClipView(clipView)
        }
    }

    func invalidatePresentationParagraphs(containing ranges: [NSRange]) {
        guard !ranges.isEmpty,
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString
        else { return }
        var seen: Set<NSRange> = []
        for range in ranges {
            let paragraphRange = storage.paragraphRange(for: range.clamped(toLength: storage.length))
            guard seen.insert(paragraphRange).inserted,
                  let textRange = NSTextRange(paragraphRange, in: textContentManager)
            else { continue }
            textLayoutManager.invalidateLayout(for: textRange)
        }
        needsDisplay = true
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
        if let imageSnapped = wysiwygImagePresentationSnappedCaretOffset(offset, preferring: direction) {
            return imageSnapped
        }
        if let tableSnapped = wysiwygTablePresentationSnappedCaretOffset(offset, preferring: direction) {
            return tableSnapped
        }
        guard let foldedRange = wysiwygFoldedDelimiterRange(containingInterior: offset) else { return offset }
        return WYSIWYGCaretSnap.snap(offset: offset, foldedDelimiterRanges: [foldedRange], preferring: direction)
    }

    func wysiwygFoldedDelimiterRange(containingInterior offset: Int) -> NSRange? {
        guard wysiwygZeroWidthContentStorageDelegate != nil,
              let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage,
              offset > 0, offset < textStorage.length
        else { return nil }
        var effectiveRange = NSRange(location: 0, length: 0)
        let value = textStorage.attribute(
            WYSIWYGInlineFoldPresentation.foldedDelimiterAttribute,
            at: offset - 1,
            longestEffectiveRange: &effectiveRange,
            in: NSRange(location: 0, length: textStorage.length)
        )
        guard (value as? Bool) == true, offset < NSMaxRange(effectiveRange) else { return nil }
        return effectiveRange
    }

    func applyWYSIWYGComposedCharacterMovement(delta: Int, extending: Bool) -> Bool {
        guard wysiwygZeroWidthContentStorageDelegate != nil,
              !hasMarkedText(),
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString
        else { return false }
        let selection = selectedRange().clamped(toLength: storage.length)
        if extending {
            guard let previous = currentWYSIWYGSelectionExtension() else { return false }
            let moved = delta < 0
                ? storage.composedCharacterBoundary(before: previous.activeEnd)
                : storage.composedCharacterBoundary(after: previous.activeEnd)
            setWYSIWYGSelection(anchor: previous.anchor, activeEnd: moved)
        } else {
            let base = delta < 0 ? selection.location : NSMaxRange(selection)
            let movedLocation = selection.length > 0 ? base : delta < 0
                ? storage.composedCharacterBoundary(before: base)
                : storage.composedCharacterBoundary(after: base)
            let snapped = wysiwygSnappedCaretOffset(movedLocation, preferring: delta < 0 ? .backward : .forward)
            textSelection = NSRange(location: snapped, length: 0)
        }
        return true
    }

    func currentWYSIWYGSelectionExtension() -> (anchor: Int, activeEnd: Int)? {
        guard let selection = textLayoutManager.textSelections.last, let range = selection.textRanges.last else {
            return nil
        }
        let docStart = textContentManager.documentRange.location
        let start = textContentManager.offset(from: docStart, to: range.location)
        let end = textContentManager.offset(from: docStart, to: range.endLocation)
        return selection.affinity == .upstream ? (end, start) : (start, end)
    }

    func setWYSIWYGSelection(anchor: Int, activeEnd: Int) {
        guard isSelectable else { return }
        if anchor == activeEnd {
            textSelection = NSRange(location: anchor, length: 0)
            return
        }
        let docStart = textContentManager.documentRange.location
        guard let start = textContentManager.location(docStart, offsetBy: min(anchor, activeEnd)),
              let end = textContentManager.location(docStart, offsetBy: max(anchor, activeEnd)),
              let range = NSTextRange(location: start, end: end)
        else { return }
        textLayoutManager.textSelections = [NSTextSelection(
            range: range, affinity: activeEnd < anchor ? .upstream : .downstream, granularity: .character
        )]
        needsLayout = true
    }
}

private extension NSString {
    func composedCharacterBoundary(before offset: Int) -> Int {
        let clamped = min(max(offset, 0), length)
        return clamped > 0 ? rangeOfComposedCharacterSequence(at: clamped - 1).location : 0
    }

    func composedCharacterBoundary(after offset: Int) -> Int {
        let clamped = min(max(offset, 0), length)
        return clamped < length ? NSMaxRange(rangeOfComposedCharacterSequence(at: clamped)) : length
    }
}
