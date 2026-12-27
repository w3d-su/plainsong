import AppKit
import MarkdownCore
import STTextView

@MainActor
final class MarkdownSTTextView: STTextView {
    let inputUndo = EditorInputUndo()
    override var isEditable: Bool {
        didSet {
            if oldValue, !isEditable { cancelComplete(nil) }
            guard !isEditable, hasMarkedText() else { return }
            // The read-only view no longer exposes its input context. Notify the
            // context that owned the composition only on the editable transition.
            let context = oldValue ? super.inputContext : nil
            if let coordinator = textDelegate as? MarkdownTextViewCoordinator {
                coordinator.cancelReadOnlyComposition(in: self, discarding: context)
            } else {
                context?.discardMarkedText()
                if hasMarkedText() { unmarkText() }
            }
        }
    }

    override var inputContext: NSTextInputContext? {
        isEditable ? super.inputContext : nil
    }

    var pasteHandler: ((MarkdownSTTextView, NSPasteboard) -> Bool)?
    var imageFileDropHandler: ((MarkdownSTTextView, [URL]) -> Bool)?
    var windowAttachmentHandler: ((MarkdownSTTextView) -> Void)?
    var completionPresentation: EditorCompletionPresentation?
    var completionWindowObserver: CoordinatorNotificationObserver?
    private(set) var isSuppressingIntermediateMarkedTextRemoval = false
    /// The current insertText call commits marked text, which is always one replacement.
    private(set) var isCommittingMarkedText = false
    private var markedTextReplacementRange: NSRange?
    private var isMarkedTextReplacementRangeConfirmed = false
    var wysiwygZeroWidthContentStorageDelegate: WYSIWYGZeroWidthTextContentStorageDelegate?
    var hasDeferredImageMarkerRemoval = false
    var replacePresentationSnapshot: EditorReplacePresentationSnapshot?
    var typedFenceOpener = TypedFenceOpener()
    private var previousTextContentStorageDelegate: NSTextContentStorageDelegate?
    /// Source lines for scroll sync and line numbers, edited in place as the text changes.
    private(set) lazy var lineIndexCache = EditorLineIndexCache(textView: self)
    /// EditorKit's line-number gutter, tiled by `EditorScrollView`. STTextView's own gutter
    /// (`showsLineNumbers`) stays off.
    var lineNumberGutter: EditorLineNumberGutterView?
    /// Selection overlay color. The built-in system color needs no extra painting.
    var editorSelectionColor: NSColor? {
        didSet {
            guard editorSelectionColor != oldValue else { return }
            refreshEditorSelectionColor()
        }
    }

    var selectionColorRefresh: Task<Void, Never>?
    var observesEditorSelectionColor = false
    var editorSelectionColorObserver: NSObjectProtocol?
    var isEnforcingSelectionColor = false
    var enforcesCustomSelectionColor = false
    /// STTextView's selection container. It is created with the text view, so one lookup
    /// is enough; a missing container is remembered too, or a renamed view would make
    /// every layout scan the document again. Highlight views themselves are rebuilt.
    weak var cachedEditorSelectionContainer: NSView?
    var didResolveEditorSelectionContainer = false
    var selectionHighlightTreeScans = 0
    /// Set while text selected here is being dragged.
    var textDragOrigin: EditorTextDragOrigin?

    override func cleanUpAfterDragOperation() {
        super.cleanUpAfterDragOperation()
        textDragOrigin = nil
    }

    override init(frame frameRect: NSRect) {
        _ = Self.selectionMenuValidation
        super.init(frame: frameRect)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshEditorSelectionColor()
    }

    override func layout() {
        super.layout()
        // Viewport layout rebuilds selection overlays with the system color.
        // Repaint only while a custom color is in force; built-in typing stays a flag check.
        guard !isEnforcingSelectionColor else { return }
        let usesCustomSelection = editorSelectionColor != nil
            && editorSelectionColor != .selectedTextBackgroundColor
        guard usesCustomSelection || enforcesCustomSelectionColor else { return }
        isEnforcingSelectionColor = true
        defer { isEnforcingSelectionColor = false }
        if usesCustomSelection, let editorSelectionColor {
            paintEditorSelectionColor(editorSelectionColor)
            enforcesCustomSelectionColor = true
        } else {
            releaseCustomSelectionTint(in: self)
            enforcesCustomSelectionColor = false
        }
    }

    /// STTextView's scroll view setup, on the scroll view that tiles the line-number gutter.
    override static func scrollableTextView(frame: NSRect = .zero) -> NSScrollView {
        let scrollView = EditorScrollView(frame: frame)
        let textView = MarkdownSTTextView()
        textView.shouldDimissCompletionOnSelectionChange = false
        scrollView.clipsToBounds = true
        scrollView.wantsLayer = true
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.drawsBackground = false
        scrollView.documentView = textView
        return scrollView
    }

    /// `nil === nil` would match in source mode, where document installation disables
    /// folding on SwiftUI updates while typing: the whole-document invalidation then
    /// walked every layout fragment and relaid out the viewport on each keystroke.
    static func isInstalled(
        _ zeroWidthDelegate: WYSIWYGZeroWidthTextContentStorageDelegate?,
        in textContentStorage: NSTextContentStorage
    ) -> Bool {
        guard let zeroWidthDelegate else { return false }
        return textContentStorage.delegate === zeroWidthDelegate
    }

    @discardableResult
    func setWYSIWYGZeroWidthFoldingEnabled(_ isEnabled: Bool) -> Bool {
        guard let textContentStorage = textContentManager as? NSTextContentStorage else {
            return false
        }

        if isEnabled {
            if Self.isInstalled(wysiwygZeroWidthContentStorageDelegate, in: textContentStorage) {
                return true
            }

            let previousDelegate = textContentStorage.delegate
            let zeroWidthDelegate = WYSIWYGZeroWidthTextContentStorageDelegate(
                previousDelegate: previousDelegate
            )
            previousTextContentStorageDelegate = previousDelegate
            wysiwygZeroWidthContentStorageDelegate = zeroWidthDelegate
            textContentStorage.delegate = zeroWidthDelegate
            textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
            return true
        } else {
            if Self.isInstalled(wysiwygZeroWidthContentStorageDelegate, in: textContentStorage) {
                textContentStorage.delegate = previousTextContentStorageDelegate
                textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
            }
            wysiwygZeroWidthContentStorageDelegate?.previousDelegate = nil
            wysiwygZeroWidthContentStorageDelegate = nil
            previousTextContentStorageDelegate = nil
            return true
        }
    }

    override var isCompletionActive: Bool {
        hasRequestedCompletion && super.isCompletionActive
    }

    override func mouseDown(with event: NSEvent) {
        focusForMouseInteractionIfNeeded()

        guard wysiwygZeroWidthContentStorageDelegate != nil,
              !hasMarkedText(),
              let caret = wysiwygZeroWidthCharacterIndex(at: convert(event.locationInWindow, from: nil))
        else {
            super.mouseDown(with: event)
            return
        }

        if event.clickCount >= 2 {
            textSelection = NSRange(location: caret, length: 0)
            // Keep native word/paragraph semantics after mapping the projected hit to raw text.
            if event.clickCount == 2 {
                super.selectWord(self)
            } else {
                super.selectParagraph(self)
            }
        } else if event.modifierFlags.contains(.shift) {
            // Pointer-extend (drag/shift-click) keeps raw offsets so the selection can
            // span folded delimiters and copy exact raw Markdown.
            let anchor = currentWYSIWYGSelectionExtension()?.anchor ?? selectedRange().location
            setWYSIWYGSelection(anchor: anchor, activeEnd: caret)
        } else {
            // A plain click resolving to a hidden-delimiter offset snaps to the adjacent
            // visible boundary in the same pass as the reveal (no one-frame jump).
            let snappedCaret = wysiwygSnappedCaretOffset(caret, preferring: .nearest)
            textSelection = NSRange(location: snappedCaret, length: 0)
            revealWYSIWYGImagePresentationIfNeeded(at: caret)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()

        observeCompletionWindow(window)
        if window != nil {
            windowAttachmentHandler?(self)
            // Leaving the last window removed the selection observer; a custom color
            // set before that would no longer repaint new selections.
            refreshEditorSelectionColor()
        } else {
            removeEditorSelectionColorObserver()
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard isEditable else { return }
        let wasCommittingMarkedText = isCommittingMarkedText
        isCommittingMarkedText = hasMarkedText()
        defer { isCommittingMarkedText = wasCommittingMarkedText }

        if replacementRange == .notFound, hasMarkedText() {
            let markedRange = markedRange()
            if markedRange.location != NSNotFound {
                let effectiveReplacementRange = markedTextReplacementRange ?? NSRange(
                    location: markedRange.location,
                    length: 0
                )
                isSuppressingIntermediateMarkedTextRemoval = true
                unmarkText()
                textSelection = effectiveReplacementRange
                isSuppressingIntermediateMarkedTextRemoval = false
                markedTextReplacementRange = nil
                isMarkedTextReplacementRangeConfirmed = false
                let lengthBeforeInsertion = (textContentManager as? NSTextContentStorage)?.textStorage?.length
                insertNativeText(string, replacementRange: effectiveReplacementRange)
                ensureInsertionPointAfterInsertedText(
                    string,
                    replacing: effectiveReplacementRange,
                    lengthBeforeInsertion: lengthBeforeInsertion
                )
                return
            }
        }

        if replacementRange == .notFound {
            ensureInsertionPointIfNeeded()
        }

        insertNativeText(string, replacementRange: replacementRange)
    }

    func insertNativeText(_ string: Any, replacementRange: NSRange) {
        if replacementRange == .notFound, hasMultipleTextRanges, !isCommittingMarkedText {
            performDirectEdit { super.insertText(string, replacementRange: replacementRange) }
        } else {
            inputUndo.perform { super.insertText(string, replacementRange: replacementRange) }
        }
    }

    override func moveLeft(_ sender: Any?) {
        guard applyWYSIWYGComposedCharacterMovement(delta: -1, extending: false) else {
            super.moveLeft(sender)
            return
        }
    }

    override func moveRight(_ sender: Any?) {
        guard applyWYSIWYGComposedCharacterMovement(delta: 1, extending: false) else {
            super.moveRight(sender)
            return
        }
    }

    override func moveLeftAndModifySelection(_ sender: Any?) {
        guard applyWYSIWYGComposedCharacterMovement(delta: -1, extending: true) else {
            super.moveLeftAndModifySelection(sender)
            return
        }
    }

    override func moveRightAndModifySelection(_ sender: Any?) {
        guard applyWYSIWYGComposedCharacterMovement(delta: 1, extending: true) else {
            super.moveRightAndModifySelection(sender)
            return
        }
    }

    private func wysiwygZeroWidthCharacterIndex(at pointInView: CGPoint) -> Int? {
        let point = CGPoint(x: pointInView.x - (gutterView?.frame.width ?? 0), y: pointInView.y)
        return WYSIWYGPointerHitTest.characterIndex(at: point, in: self).offset
    }
}

private extension MarkdownSTTextView {
    func focusForMouseInteractionIfNeeded() {
        guard acceptsFirstResponder,
              window?.firstResponder !== self
        else {
            return
        }

        ensureInsertionPointIfNeeded()
        window?.makeFirstResponder(self)
    }

    func ensureInsertionPointIfNeeded() {
        guard selectedRange().location == NSNotFound else {
            return
        }

        textSelection = NSRange(location: 0, length: 0)
    }
}

/// Caret edge-snapping for the WYSIWYG presentation.
///
/// When a *collapsed* caret would rest strictly inside a folded (zero-width) delimiter
/// run, it is relocated to that run's edge so it never visually sits on hidden
/// delimiters. Selection ranges are never clamped — only the caret rest position moves,
/// so a selection may still span raw delimiter offsets and copy stays exact raw Markdown.
enum WYSIWYGCaretSnap {
    enum Direction {
        /// Keyboard movement toward higher offsets — snap to the run's trailing edge.
        case forward
        /// Keyboard movement toward lower offsets — snap to the run's leading edge.
        case backward
        /// Pointer hit-test with no travel direction — snap to the nearer edge.
        case nearest
    }

    /// Returns `offset` unchanged unless it is strictly interior to one of
    /// `foldedDelimiterRanges`, in which case it snaps to that run's edge per `direction`.
    static func snap(offset: Int, foldedDelimiterRanges: [NSRange], preferring direction: Direction) -> Int {
        for range in foldedDelimiterRanges where offset > range.location && offset < NSMaxRange(range) {
            switch direction {
            case .forward:
                return NSMaxRange(range)
            case .backward:
                return range.location
            case .nearest:
                let distanceToLeading = offset - range.location
                let distanceToTrailing = NSMaxRange(range) - offset
                return distanceToLeading <= distanceToTrailing ? range.location : NSMaxRange(range)
            }
        }
        return offset
    }
}

extension MarkdownSTTextView {
    func capturePotentialMarkedTextReplacementRange(_ range: NSRange) {
        guard markedTextReplacementRange == nil,
              range.location != NSNotFound
        else {
            return
        }
        markedTextReplacementRange = range
        isMarkedTextReplacementRangeConfirmed = false
    }

    func confirmPotentialMarkedTextReplacementRange(_ range: NSRange) {
        guard let candidate = markedTextReplacementRange,
              !isMarkedTextReplacementRangeConfirmed,
              range.location != NSNotFound
        else {
            return
        }

        // STTextView reports a zero-length native insertion when an initial
        // `.notFound` marked-text request begins over a selection. Preserve that
        // selected replacement span because it still exists after `unmarkText()`.
        // An explicit range is already removed while installing marked text, so its
        // final commit inserts at that range's lower boundary after the mark is
        // removed. An explicit zero-length range at another location does likewise.
        if range.length > 0 || range.location != candidate.location {
            markedTextReplacementRange = NSRange(location: range.location, length: 0)
        }
        isMarkedTextReplacementRangeConfirmed = true
    }

    func discardUnconfirmedMarkedTextReplacementRange() {
        guard !isMarkedTextReplacementRangeConfirmed else { return }
        markedTextReplacementRange = nil
    }

    func clearPotentialMarkedTextReplacementRangeIfUnmarked() {
        guard !hasMarkedText(),
              !isSuppressingIntermediateMarkedTextRemoval
        else {
            return
        }
        markedTextReplacementRange = nil
        isMarkedTextReplacementRangeConfirmed = false
    }
}
