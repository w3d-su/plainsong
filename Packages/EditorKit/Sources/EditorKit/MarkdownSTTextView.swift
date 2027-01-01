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
            // The read-only view no longer exposes its input context. Notify the context that
            // owned the composition only on the editable transition.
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

    override var isCompletionActive: Bool {
        hasRequestedCompletion && super.isCompletionActive
    }

    var completionPresentation: EditorCompletionPresentation?, completionWindowObserver: NotificationToken?
    var typedFenceOpener = TypedFenceOpener()
    /// Set while text selected here is being dragged.
    var textDragOrigin: EditorTextDragOrigin?
    var pasteHandler: ((MarkdownSTTextView, NSPasteboard) -> Bool)?
    var imageFileDropHandler: ((MarkdownSTTextView, [URL]) -> Bool)?
    var windowAttachmentHandler: ((MarkdownSTTextView) -> Void)?
    var layoutHandler: ((MarkdownSTTextView) -> Void)?
    private(set) var isSuppressingMarkedTextRemoval = false
    /// The current insertText call commits marked text, which is always one replacement.
    private(set) var isCommittingMarkedText = false
    private var markedTextReplacementRange: NSRange?, isMarkedTextReplacementRangeConfirmed = false
    var wysiwygZeroWidthContentStorageDelegate: WYSIWYGZeroWidthTextContentStorageDelegate?
    var replacePresentationSnapshot: EditorReplacePresentationSnapshot?
    private var previousTextContentStorageDelegate: NSTextContentStorageDelegate?
    /// Source lines for scroll sync and line numbers, edited in place as the text changes.
    private(set) lazy var lineIndexCache = EditorLineIndexCache(textView: self)
    /// EditorKit's line-number gutter, tiled by `EditorScrollView`. STTextView's own gutter
    /// (`showsLineNumbers`) stays off.
    var lineNumberGutter: EditorLineNumberGutterView?
    /// Selection overlay color. The built-in system color needs no extra painting.
    var editorSelectionColor: NSColor? {
        didSet { if editorSelectionColor != oldValue { refreshEditorSelectionColor() } }
    }

    var selectionColorRefresh: Task<Void, Never>?, editorSelectionColorObserver: NotificationToken?
    var isEnforcingSelectionColor = false, enforcesCustomSelectionColor = false
    /// STTextView's selection container. It is created with the text view, so one lookup
    /// is enough; a missing container is remembered too, or a renamed view would make
    /// every layout scan the document again. Highlight views themselves are rebuilt.
    weak var cachedEditorSelectionContainer: NSView?
    var didResolveEditorSelectionContainer = false, selectionHighlightTreeScans = 0

    override init(frame frameRect: NSRect) {
        _ = Self.selectionMenuValidation
        super.init(frame: frameRect)
    }

    override func cleanUpAfterDragOperation() {
        super.cleanUpAfterDragOperation()
        textDragOrigin = nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshEditorSelectionColor()
    }

    override func layout() {
        super.layout()
        layoutHandler?(self)
        // Viewport layout rebuilds selection overlays with the system color.
        // Repaint only while a custom color is in force; built-in typing stays a flag check.
        guard !isEnforcingSelectionColor else { return }
        let usesCustom = editorSelectionColor != nil && editorSelectionColor != .selectedTextBackgroundColor
        guard usesCustom || enforcesCustomSelectionColor else { return }
        isEnforcingSelectionColor = true
        defer { isEnforcingSelectionColor = false }
        if usesCustom, let color = editorSelectionColor {
            paintEditorSelectionColor(color)
            enforcesCustomSelectionColor = true
        } else {
            releaseCustomSelectionTint(in: self)
            enforcesCustomSelectionColor = false
        }
    }

    /// STTextView's scroll view setup, on the scroll view that tiles the line-number gutter.
    override static func scrollableTextView(frame: NSRect = .zero) -> NSScrollView {
        let scroll = EditorScrollView(frame: frame)
        scroll.clipsToBounds = true
        scroll.wantsLayer = true
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        let textView = MarkdownSTTextView()
        textView.shouldDimissCompletionOnSelectionChange = false
        scroll.documentView = textView
        return scroll
    }

    /// `nil === nil` would match in source mode, where document installation disables
    /// folding on SwiftUI updates while typing: the whole-document invalidation then
    /// walked every layout fragment and relaid out the viewport on each keystroke.
    static func isInstalled(
        _ delegate: WYSIWYGZeroWidthTextContentStorageDelegate?, in storage: NSTextContentStorage
    ) -> Bool {
        delegate.map { storage.delegate === $0 } ?? false
    }

    @discardableResult
    func setWYSIWYGZeroWidthFoldingEnabled(_ isEnabled: Bool) -> Bool {
        guard let storage = textContentManager as? NSTextContentStorage else { return false }
        let installed = Self.isInstalled(wysiwygZeroWidthContentStorageDelegate, in: storage)
        if isEnabled {
            if installed { return true }
            let prev = storage.delegate, delegate = WYSIWYGZeroWidthTextContentStorageDelegate(previousDelegate: prev)
            previousTextContentStorageDelegate = prev
            wysiwygZeroWidthContentStorageDelegate = delegate
            storage.delegate = delegate
            textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
        } else {
            if installed {
                storage.delegate = previousTextContentStorageDelegate
                textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
            }
            wysiwygZeroWidthContentStorageDelegate?.previousDelegate = nil
            wysiwygZeroWidthContentStorageDelegate = nil
            previousTextContentStorageDelegate = nil
        }
        return true
    }

    override func mouseDown(with event: NSEvent) {
        if acceptsFirstResponder, window?.firstResponder !== self {
            if selectedRange().location == NSNotFound { textSelection = NSRange(0, 0) }
            window?.makeFirstResponder(self)
        }
        let pt = convert(event.locationInWindow, from: nil)
        let hitPt = CGPoint(x: pt.x - (gutterView?.frame.width ?? 0), y: pt.y)
        guard wysiwygZeroWidthContentStorageDelegate != nil, !hasMarkedText(),
              let caret = WYSIWYGPointerHitTest.characterIndex(at: hitPt, in: self).offset
        else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount >= 2 {
            textSelection = NSRange(caret, 0)
            if event.clickCount == 2 { super.selectWord(self) } else { super.selectParagraph(self) }
        } else if event.modifierFlags.contains(.shift) {
            // Pointer-extend (drag/shift-click) keeps raw offsets so the selection can
            // span folded delimiters and copy exact raw Markdown.
            let anchor = currentWYSIWYGSelectionExtension()?.anchor ?? selectedRange().location
            setWYSIWYGSelection(anchor: anchor, activeEnd: caret)
        } else {
            textSelection = NSRange(wysiwygSnappedCaretOffset(caret, preferring: .nearest), 0)
            revealWYSIWYGImagePresentationIfNeeded(at: caret)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeCompletionWindow(window)
        if window != nil {
            windowAttachmentHandler?(self)
            refreshEditorSelectionColor()
        } else {
            removeEditorSelectionColorObserver()
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        guard isEditable else { return }
        let wasCommitting = isCommittingMarkedText
        isCommittingMarkedText = hasMarkedText()
        defer { isCommittingMarkedText = wasCommitting }
        if replacementRange == .notFound, hasMarkedText(), markedRange().location != NSNotFound {
            let raw = markedTextReplacementRange ?? NSRange(markedRange().location, 0)
            isSuppressingMarkedTextRemoval = true
            unmarkText()
            let storage = (textContentManager as? NSTextContentStorage)?.textStorage
            let range = raw.clamped(toLength: storage?.length ?? 0)
            textSelection = range
            isSuppressingMarkedTextRemoval = false
            commitMarkedInsert(string, range: range, storage: storage)
            return
        }
        if replacementRange == .notFound, selectedRange().location == NSNotFound { textSelection = NSRange(0, 0) }
        insertNativeText(string, replacementRange: replacementRange)
    }

    func insertNativeText(_ string: Any, replacementRange: NSRange) {
        if replacementRange == .notFound, hasMultipleTextRanges, !isCommittingMarkedText {
            performDirectEdit { super.insertText(string, replacementRange: replacementRange) }
        } else {
            inputUndo.perform { super.insertText(string, replacementRange: replacementRange) }
        }
    }

    private func commitMarkedInsert(_ string: Any, range: NSRange, storage: NSTextStorage?) {
        markedTextReplacementRange = nil
        isMarkedTextReplacementRangeConfirmed = false
        let lenBefore = storage?.length
        insertNativeText(string, replacementRange: range)
        let inserted = (string as? NSAttributedString)?.string ?? string as? String
        guard let inserted, let lenBefore, let text = storage?.mutableString,
              text.length == lenBefore - range.length + inserted.utf16.count else { return }
        let insRange = NSRange(range.location, inserted.utf16.count)
        if NSMaxRange(insRange) <= text.length, ExactSourceText.matches(text.substring(with: insRange), inserted) {
            textSelection = NSRange(NSMaxRange(insRange), 0)
        }
    }

    override func moveLeft(_ sender: Any?) {
        if !applyWYSIWYGComposedCharacterMovement(delta: -1, extending: false) { super.moveLeft(sender) }
    }

    override func moveRight(_ sender: Any?) {
        if !applyWYSIWYGComposedCharacterMovement(delta: 1, extending: false) { super.moveRight(sender) }
    }

    override func moveLeftAndModifySelection(_ sender: Any?) {
        if !applyWYSIWYGComposedCharacterMovement(delta: -1, extending: true) {
            super.moveLeftAndModifySelection(sender)
        }
    }

    override func moveRightAndModifySelection(_ sender: Any?) {
        if !applyWYSIWYGComposedCharacterMovement(delta: 1, extending: true) {
            super.moveRightAndModifySelection(sender)
        }
    }
}

// MARK: - Marked Text Replacement Range

extension MarkdownSTTextView {
    func capturePotentialMarkedTextReplacementRange(_ range: NSRange) {
        guard markedTextReplacementRange == nil, range.location != NSNotFound else { return }
        markedTextReplacementRange = range
        isMarkedTextReplacementRangeConfirmed = false
    }

    func confirmPotentialMarkedTextReplacementRange(_ range: NSRange) {
        guard let cand = markedTextReplacementRange, !isMarkedTextReplacementRangeConfirmed,
              range.location != NSNotFound else { return }
        if range.length > 0 || range.location != cand.location {
            markedTextReplacementRange = NSRange(range.location, 0)
        }
        isMarkedTextReplacementRangeConfirmed = true
    }

    func discardUnconfirmedMarkedTextReplacementRange() {
        if !isMarkedTextReplacementRangeConfirmed { markedTextReplacementRange = nil }
    }

    func clearPotentialMarkedTextReplacementRangeIfUnmarked() {
        guard !hasMarkedText(), !isSuppressingMarkedTextRemoval else { return }
        markedTextReplacementRange = nil
        isMarkedTextReplacementRangeConfirmed = false
    }
}
