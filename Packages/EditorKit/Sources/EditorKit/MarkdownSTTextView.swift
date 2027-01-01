import AppKit
import MarkdownCore
import STTextView

@MainActor
final class MarkdownSTTextView: STTextView {
    var pasteHandler: ((MarkdownSTTextView, NSPasteboard) -> Bool)?
    var imageFileDropHandler: ((MarkdownSTTextView, [URL]) -> Bool)?
    var windowAttachmentHandler: ((MarkdownSTTextView) -> Void)?
    private(set) var isSuppressingMarkedTextRemoval = false
    private var markedTextReplacementRange: NSRange?, isMarkedTextReplacementRangeConfirmed = false
    var wysiwygZeroWidthContentStorageDelegate: WYSIWYGZeroWidthTextContentStorageDelegate?
    var replacePresentationSnapshot: EditorReplacePresentationSnapshot?
    private var previousTextContentStorageDelegate: NSTextContentStorageDelegate?
    private var storedLineIndexCache: EditorLineIndexCache?
    var lineIndexCache: EditorLineIndexCache {
        if let storedLineIndexCache { return storedLineIndexCache }
        let created = EditorLineIndexCache(textView: self); storedLineIndexCache = created; return created
    }

    func clearLineIndexCache() {
        storedLineIndexCache?.reset(); storedLineIndexCache = nil
    }

    /// Replaces storage in place without `STTextView.replaceCharacters` copies or deferred scroll layout.
    override var text: String? {
        get { super.text }
        set {
            guard let storage = (textContentManager as? NSTextContentStorage)?.textStorage
            else { super.text = newValue; return }
            let source = newValue ?? "", prev = selectedRange().location
            let mgr = undoManager, restoreUndo = mgr?.isUndoRegistrationEnabled == true
            if restoreUndo { mgr?.disableUndoRegistration() }
            defer { if restoreUndo { mgr?.enableUndoRegistration() } }
            resetTypingAttributes(); let attrs = typingAttributes
            storage.beginEditing(); storage.replaceCharacters(in: NSRange(0, storage.length), with: source)
            if storage.length > 0 { storage.setAttributes(attrs, range: NSRange(0, storage.length)) }
            storage.endEditing()
            let docStart = textContentManager.documentRange.location
            let off = prev == NSNotFound ? 0 : min(max(0, prev), storage.length)
            let range = NSTextRange(location: textContentManager.location(docStart, offsetBy: off) ?? docStart)
            let sel = NSTextSelection(range: range, affinity: .downstream, granularity: .character)
            textLayoutManager.textSelections = [sel]; needsLayout = true; needsDisplay = true
            NotificationCenter.default.post(name: STTextView.textDidChangeNotification, object: self)
        }
    }

    var lineNumberGutter: EditorLineNumberGutterView?
    var editorSelectionColor: NSColor? {
        didSet { if editorSelectionColor != oldValue { refreshEditorSelectionColor() } }
    }

    var selectionColorRefresh: Task<Void, Never>?, editorSelectionColorObserver: NotificationToken?
    var isEnforcingSelectionColor = false, enforcesCustomSelectionColor = false
    weak var cachedEditorSelectionContainer: NSView?
    var didResolveEditorSelectionContainer = false, selectionHighlightTreeScans = 0

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance(); refreshEditorSelectionColor()
    }

    override func layout() {
        super.layout()
        guard !isEnforcingSelectionColor else { return }
        let usesCustom = editorSelectionColor != nil && editorSelectionColor != .selectedTextBackgroundColor
        guard usesCustom || enforcesCustomSelectionColor else { return }
        isEnforcingSelectionColor = true; defer { isEnforcingSelectionColor = false }
        if usesCustom, let color = editorSelectionColor {
            paintEditorSelectionColor(color); enforcesCustomSelectionColor = true
        } else { releaseCustomSelectionTint(in: self); enforcesCustomSelectionColor = false }
    }

    override static func scrollableTextView(frame: NSRect = .zero) -> NSScrollView {
        let scroll = EditorScrollView(frame: frame)
        scroll.clipsToBounds = true; scroll.wantsLayer = true; scroll.drawsBackground = false
        scroll.hasVerticalScroller = true; scroll.hasHorizontalScroller = true
        scroll.documentView = MarkdownSTTextView(); return scroll
    }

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
            previousTextContentStorageDelegate = prev; wysiwygZeroWidthContentStorageDelegate = delegate
            storage.delegate = delegate; textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
        } else {
            if installed {
                storage.delegate = previousTextContentStorageDelegate
                textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
            }
            wysiwygZeroWidthContentStorageDelegate?.previousDelegate = nil
            wysiwygZeroWidthContentStorageDelegate = nil; previousTextContentStorageDelegate = nil
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if Self.shouldReserveMarkedTextKeyForInputContext(event, hasMarkedText: hasMarkedText()) {
            let snap = captureMarkedTextSnapshot()
            if let inputContext {
                _ = inputContext.handleEvent(event); restoreMarkedTextIfInputContextDiscarded(snap, after: event)
            }
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if !hasMarkedText(), !isCompletionActive, EditorFindActionHooks.cancelFind?(window) == true { return }
        super.cancelOperation(sender)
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
        else { super.mouseDown(with: event); return }
        if event.clickCount >= 2 {
            textSelection = NSRange(caret, 0)
            if event.clickCount == 2 { super.selectWord(self) } else { super.selectParagraph(self) }
        } else if event.modifierFlags.contains(.shift) {
            let anchor = currentWYSIWYGSelectionExtension()?.anchor ?? selectedRange().location
            setWYSIWYGSelection(anchor: anchor, activeEnd: caret)
        } else {
            textSelection = NSRange(wysiwygSnappedCaretOffset(caret, preferring: .nearest), 0)
            revealWYSIWYGImagePresentationIfNeeded(at: caret)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            windowAttachmentHandler?(self); refreshEditorSelectionColor()
        } else {
            removeEditorSelectionColorObserver()
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let storage = (textContentManager as? NSTextContentStorage)?.textStorage
        if hasMarkedText() {
            if replacementRange == .notFound {
                let marked = markedRange()
                if marked.location != NSNotFound {
                    let raw = markedTextReplacementRange ?? NSRange(marked.location, 0)
                    isSuppressingMarkedTextRemoval = true; unmarkText()
                    let eff = raw.clamped(toLength: storage?.length ?? 0)
                    textSelection = eff; isSuppressingMarkedTextRemoval = false
                    commitMarkedInsert(string, range: eff, storage: storage); return
                }
            } else {
                let eff = replacementRange.clamped(toLength: storage?.length ?? 0)
                commitMarkedInsert(string, range: eff, storage: storage); return
            }
        }
        if replacementRange == .notFound, selectedRange().location == NSNotFound { textSelection = NSRange(0, 0) }
        super.insertText(string, replacementRange: replacementRange)
    }

    private func commitMarkedInsert(_ string: Any, range: NSRange, storage: NSTextStorage?) {
        markedTextReplacementRange = nil; isMarkedTextReplacementRangeConfirmed = false
        let lenBefore = storage?.length
        super.insertText(string, replacementRange: range)
        let insLen = (string as? String)?.utf16.count ?? (string as? NSAttributedString)?.length
        guard let insLen, let lenBefore, let text = storage?.mutableString,
              text.length == lenBefore - range.length + insLen else { return }
        let insRange = NSRange(range.location, insLen)
        let inserted = (string as? NSAttributedString)?.string ?? string as? String
        if NSMaxRange(insRange) <= text.length, let inserted,
           ExactSourceText.matches(text.substring(with: insRange), inserted)
        { textSelection = NSRange(NSMaxRange(insRange), 0) }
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

// MARK: - Marked Text Commit & O(1) Input-Context Recovery

private struct MarkedTextLocalSnapshot {
    let range: NSRange, markedText: String, totalUTF16Length: Int, prefixSlice, suffixSlice: String
}

extension MarkdownSTTextView {
    func capturePotentialMarkedTextReplacementRange(_ range: NSRange) {
        guard markedTextReplacementRange == nil, range.location != NSNotFound else { return }
        markedTextReplacementRange = range; isMarkedTextReplacementRangeConfirmed = false
    }

    func confirmPotentialMarkedTextReplacementRange(_ range: NSRange) {
        guard let cand = markedTextReplacementRange, !isMarkedTextReplacementRangeConfirmed,
              range.location != NSNotFound else { return }
        if range.length > 0 || range.location != cand
            .location { markedTextReplacementRange = NSRange(range.location, 0) }
        isMarkedTextReplacementRangeConfirmed = true
    }

    func discardUnconfirmedMarkedTextReplacementRange() {
        if !isMarkedTextReplacementRangeConfirmed { markedTextReplacementRange = nil }
    }

    func clearPotentialMarkedTextReplacementRangeIfUnmarked() {
        guard !hasMarkedText(), !isSuppressingMarkedTextRemoval else { return }
        markedTextReplacementRange = nil; isMarkedTextReplacementRangeConfirmed = false
    }

    static func shouldReserveMarkedTextKeyForInputContext(_ event: NSEvent, hasMarkedText: Bool) -> Bool {
        event.type == .keyDown && hasMarkedText && event.modifierFlags.isDisjoint(with: [.command, .control, .option])
            && (event.keyCode == 36 || event.keyCode == 49 || event.keyCode == 76)
    }

    /// Exact code-unit check retained for unit tests exercising stray input-context discard.
    static func discardedReplacementLength(
        currentText: String, fullText: String, markedRange: NSRange, strayReplacements: [String]
    ) -> Int? {
        let cur = currentText as NSString, full = fullText as NSString
        guard markedRange.location >= 0, NSMaxRange(markedRange) <= full.length else { return nil }
        let baseLen = full.length - markedRange.length
        for rep in [""] + strayReplacements {
            let repLen = rep.utf16.count, repRange = NSRange(markedRange.location, repLen)
            guard cur.length == baseLen + repLen, NSMaxRange(repRange) <= cur.length,
                  ExactSourceText.matches(cur.substring(with: repRange), rep),
                  ExactSourceText.matches(full.replacingCharacters(in: markedRange, with: rep), currentText)
            else { continue }
            return repLen
        }
        return nil
    }

    private func captureMarkedTextSnapshot() -> MarkedTextLocalSnapshot? {
        let range = markedRange()
        guard range.location != NSNotFound,
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString,
              range.fits(inUTF16Length: storage.length) else { return nil }
        let preStart = max(0, range.location - 32), sufStart = NSMaxRange(range)
        let sufLen = min(32, storage.length - sufStart)
        return MarkedTextLocalSnapshot(
            range: range, markedText: storage.substring(with: range), totalUTF16Length: storage.length,
            prefixSlice: storage.substring(with: NSRange(preStart, range.location - preStart)),
            suffixSlice: storage.substring(with: NSRange(sufStart, sufLen))
        )
    }

    private func restoreMarkedTextIfInputContextDiscarded(_ snapshot: MarkedTextLocalSnapshot?, after event: NSEvent) {
        guard let snap = snapshot, !hasMarkedText(),
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString else { return }
        let strays: [String] = event.keyCode == 49 ? [" "]
            : (event.keyCode == 36 || event.keyCode == 76 ? ["\n", "\r"] : [])
        let baseLen = snap.totalUTF16Length - snap.range.length
        let preLen = (snap.prefixSlice as NSString).length, sufLen = (snap.suffixSlice as NSString).length
        guard let repLen = ([""] + strays).compactMap({ rep -> Int? in
            let len = rep.utf16.count
            guard storage.length == baseLen + len else { return nil }
            let repRange = NSRange(snap.range.location, len), preStart = snap.range.location - preLen
            let sufStart = NSMaxRange(repRange)
            guard preStart >= 0, NSMaxRange(repRange) <= storage.length, sufStart + sufLen <= storage.length,
                  ExactSourceText.matches(storage.substring(with: repRange), rep),
                  ExactSourceText.matches(storage.substring(with: NSRange(preStart, preLen)), snap.prefixSlice),
                  ExactSourceText.matches(storage.substring(with: NSRange(sufStart, sufLen)), snap.suffixSlice)
            else { return nil }
            return len
        }).first else { return }
        let repRange = NSRange(snap.range.location, repLen)
        textSelection = repRange
        if !snap.markedText.isEmpty { super.insertText(snap.markedText, replacementRange: repRange) }
    }
}
