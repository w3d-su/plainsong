import AppKit
import ImageIO
import MarkdownCore
import STTextView
import UniformTypeIdentifiers

@MainActor
final class MarkdownSTTextView: STTextView {
    var pasteHandler: ((MarkdownSTTextView, NSPasteboard) -> Bool)?
    var imageFileDropHandler: ((MarkdownSTTextView, [URL]) -> Bool)?
    var windowAttachmentHandler: ((MarkdownSTTextView) -> Void)?
    private(set) var isSuppressingIntermediateMarkedTextRemoval = false
    private var markedTextReplacementRange: NSRange?
    private var isMarkedTextReplacementRangeConfirmed = false
    var wysiwygZeroWidthContentStorageDelegate: WYSIWYGZeroWidthTextContentStorageDelegate?
    var replacePresentationSnapshot: EditorReplacePresentationSnapshot?
    private var previousTextContentStorageDelegate: NSTextContentStorageDelegate?
    private(set) lazy var lineIndexCache = EditorLineIndexCache(textView: self)
    var lineNumberGutter: EditorLineNumberGutterView?

    var editorSelectionColor: NSColor? {
        didSet {
            guard editorSelectionColor != oldValue else { return }
            refreshEditorSelectionColor()
        }
    }

    var selectionColorRefresh: Task<Void, Never>?
    var editorSelectionColorObserver: NotificationToken?
    var isEnforcingSelectionColor = false
    var enforcesCustomSelectionColor = false
    weak var cachedEditorSelectionContainer: NSView?
    var didResolveEditorSelectionContainer = false
    var selectionHighlightTreeScans = 0

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshEditorSelectionColor()
    }

    override func layout() {
        super.layout()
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

    override static func scrollableTextView(frame: NSRect = .zero) -> NSScrollView {
        let scrollView = EditorScrollView(frame: frame)
        let textView = MarkdownSTTextView()
        scrollView.clipsToBounds = true
        scrollView.wantsLayer = true
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.drawsBackground = false
        scrollView.documentView = textView
        return scrollView
    }

    static func isInstalled(
        _ zeroWidthDelegate: WYSIWYGZeroWidthTextContentStorageDelegate?,
        in textContentStorage: NSTextContentStorage
    ) -> Bool {
        guard let zeroWidthDelegate else { return false }
        return textContentStorage.delegate === zeroWidthDelegate
    }

    @discardableResult
    func setWYSIWYGZeroWidthFoldingEnabled(_ isEnabled: Bool) -> Bool {
        guard let textContentStorage = textContentManager as? NSTextContentStorage else { return false }
        if isEnabled {
            if Self.isInstalled(wysiwygZeroWidthContentStorageDelegate, in: textContentStorage) { return true }
            let previousDelegate = textContentStorage.delegate
            let zeroWidthDelegate = WYSIWYGZeroWidthTextContentStorageDelegate(previousDelegate: previousDelegate)
            previousTextContentStorageDelegate = previousDelegate
            wysiwygZeroWidthContentStorageDelegate = zeroWidthDelegate
            textContentStorage.delegate = zeroWidthDelegate
            textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
            return true
        }
        if Self.isInstalled(wysiwygZeroWidthContentStorageDelegate, in: textContentStorage) {
            textContentStorage.delegate = previousTextContentStorageDelegate
            textLayoutManager.invalidateLayout(for: textLayoutManager.documentRange)
        }
        wysiwygZeroWidthContentStorageDelegate?.previousDelegate = nil
        wysiwygZeroWidthContentStorageDelegate = nil
        previousTextContentStorageDelegate = nil
        return true
    }

    override func keyDown(with event: NSEvent) {
        if Self.shouldReserveMarkedTextKeyForInputContext(event, hasMarkedText: hasMarkedText()) {
            let markedSnapshot = captureMarkedTextSnapshot()
            if let inputContext {
                _ = inputContext.handleEvent(event)
                restoreMarkedTextIfInputContextDiscarded(markedSnapshot, after: event)
            }
            return
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        guard !hasMarkedText(), !isCompletionActive else {
            super.cancelOperation(sender)
            return
        }
        if EditorFindActionHooks.cancelFind?(window) == true { return }
        super.cancelOperation(sender)
    }

    override func mouseDown(with event: NSEvent) {
        if acceptsFirstResponder, window?.firstResponder !== self {
            ensureInsertionPointIfNeeded()
            window?.makeFirstResponder(self)
        }
        guard wysiwygZeroWidthContentStorageDelegate != nil,
              !hasMarkedText(),
              let caret = wysiwygZeroWidthCharacterIndex(at: convert(event.locationInWindow, from: nil))
        else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount >= 2 {
            textSelection = NSRange(location: caret, length: 0)
            if event.clickCount == 2 { super.selectWord(self) } else { super.selectParagraph(self) }
        } else if event.modifierFlags.contains(.shift) {
            let anchor = currentWYSIWYGSelectionExtension()?.anchor ?? selectedRange().location
            setWYSIWYGSelection(anchor: anchor, activeEnd: caret)
        } else {
            let snappedCaret = wysiwygSnappedCaretOffset(caret, preferring: .nearest)
            textSelection = NSRange(location: snappedCaret, length: 0)
            revealWYSIWYGImagePresentationIfNeeded(at: caret)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            windowAttachmentHandler?(self)
            refreshEditorSelectionColor()
        } else {
            removeEditorSelectionColorObserver()
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let storage = (textContentManager as? NSTextContentStorage)?.textStorage
        if hasMarkedText() {
            if replacementRange == .notFound {
                let currentMarkedRange = markedRange()
                if currentMarkedRange.location != NSNotFound {
                    let rawReplacement = markedTextReplacementRange
                        ?? NSRange(location: currentMarkedRange.location, length: 0)
                    isSuppressingIntermediateMarkedTextRemoval = true
                    unmarkText()
                    let effectiveRange = rawReplacement.clamped(toLength: storage?.length ?? 0)
                    textSelection = effectiveRange
                    isSuppressingIntermediateMarkedTextRemoval = false
                    markedTextReplacementRange = nil
                    isMarkedTextReplacementRangeConfirmed = false
                    let lengthBefore = storage?.length
                    super.insertText(string, replacementRange: effectiveRange)
                    ensureInsertionPointAfterInsertedText(
                        string, replacing: effectiveRange, lengthBeforeInsertion: lengthBefore
                    )
                    return
                }
            } else {
                markedTextReplacementRange = nil
                isMarkedTextReplacementRangeConfirmed = false
                let clamped = replacementRange.clamped(toLength: storage?.length ?? 0)
                let lengthBefore = storage?.length
                super.insertText(string, replacementRange: clamped)
                ensureInsertionPointAfterInsertedText(
                    string, replacing: clamped, lengthBeforeInsertion: lengthBefore
                )
                return
            }
        }
        if replacementRange == .notFound { ensureInsertionPointIfNeeded() }
        super.insertText(string, replacementRange: replacementRange)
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

    @objc override func paste(_ sender: Any?) {
        if pasteHandler?(self, .general) == true { return }
        super.paste(sender)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if !Self.imageFileURLs(from: sender.draggingPasteboard).isEmpty {
            return imageFileDropHandler == nil ? [] : .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        if !Self.imageFileURLs(from: sender.draggingPasteboard).isEmpty {
            guard imageFileDropHandler != nil else { return [] }
            _ = super.draggingUpdated(sender)
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let imageURLs = Self.imageFileURLs(from: sender.draggingPasteboard)
        guard !imageURLs.isEmpty else { return super.performDragOperation(sender) }
        _ = super.draggingUpdated(sender)
        return imageFileDropHandler?(self, imageURLs) == true
    }

    private func ensureInsertionPointIfNeeded() {
        if selectedRange().location == NSNotFound { textSelection = NSRange(location: 0, length: 0) }
    }

    private func wysiwygZeroWidthCharacterIndex(at pointInView: CGPoint) -> Int? {
        let point = CGPoint(x: pointInView.x - (gutterView?.frame.width ?? 0), y: pointInView.y)
        return WYSIWYGPointerHitTest.characterIndex(at: point, in: self).offset
    }
}

// MARK: - Marked Text Commit & O(1) Input-Context Recovery

private struct MarkedTextLocalSnapshot {
    static let contextWindow = 32
    let range: NSRange
    let markedText: String
    let totalUTF16Length: Int
    let prefixSlice: String
    let suffixSlice: String
}

extension MarkdownSTTextView {
    func capturePotentialMarkedTextReplacementRange(_ range: NSRange) {
        guard markedTextReplacementRange == nil, range.location != NSNotFound else { return }
        markedTextReplacementRange = range
        isMarkedTextReplacementRangeConfirmed = false
    }

    func confirmPotentialMarkedTextReplacementRange(_ range: NSRange) {
        guard let candidate = markedTextReplacementRange,
              !isMarkedTextReplacementRangeConfirmed,
              range.location != NSNotFound
        else { return }
        if range.length > 0 || range.location != candidate.location {
            markedTextReplacementRange = NSRange(location: range.location, length: 0)
        }
        isMarkedTextReplacementRangeConfirmed = true
    }

    func discardUnconfirmedMarkedTextReplacementRange() {
        if !isMarkedTextReplacementRangeConfirmed { markedTextReplacementRange = nil }
    }

    func clearPotentialMarkedTextReplacementRangeIfUnmarked() {
        guard !hasMarkedText(), !isSuppressingIntermediateMarkedTextRemoval else { return }
        markedTextReplacementRange = nil
        isMarkedTextReplacementRangeConfirmed = false
    }

    func ensureInsertionPointAfterInsertedText(
        _ string: Any, replacing replacedRange: NSRange, lengthBeforeInsertion: Int?
    ) {
        guard let insertedLength = Self.utf16Length(ofInsertedText: string),
              let lengthBeforeInsertion,
              let text = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString,
              text.length == lengthBeforeInsertion - replacedRange.length + insertedLength
        else { return }
        let insertedRange = NSRange(location: replacedRange.location, length: insertedLength)
        let inserted = (string as? NSAttributedString)?.string ?? string as? String
        guard NSMaxRange(insertedRange) <= text.length,
              let inserted,
              ExactSourceText.matches(text.substring(with: insertedRange), inserted)
        else { return }
        textSelection = NSRange(location: NSMaxRange(insertedRange), length: 0)
    }

    static func utf16Length(ofInsertedText string: Any) -> Int? {
        switch string {
        case let string as String: string.utf16.count
        case let attributedString as NSAttributedString: attributedString.length
        default: nil
        }
    }

    static func shouldReserveMarkedTextKeyForInputContext(_ event: NSEvent, hasMarkedText: Bool) -> Bool {
        guard event.type == .keyDown,
              hasMarkedText,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        else { return false }
        return event.keyCode == 36 || event.keyCode == 49 || event.keyCode == 76
    }

    /// Exact code-unit check retained for unit tests exercising stray input-context discard.
    static func discardedReplacementLength(
        currentText: String, fullText: String, markedRange: NSRange, strayReplacements: [String]
    ) -> Int? {
        let current = currentText as NSString
        let full = fullText as NSString
        guard markedRange.location >= 0, NSMaxRange(markedRange) <= full.length else { return nil }
        let lengthWithoutMarked = full.length - markedRange.length
        for replacement in [""] + strayReplacements {
            let repLen = replacement.utf16.count
            let repRange = NSRange(location: markedRange.location, length: repLen)
            guard current.length == lengthWithoutMarked + repLen,
                  NSMaxRange(repRange) <= current.length,
                  ExactSourceText.matches(current.substring(with: repRange), replacement)
            else { continue }
            let expected = full.replacingCharacters(in: markedRange, with: replacement)
            if ExactSourceText.matches(expected, currentText) { return repLen }
        }
        return nil
    }

    private func captureMarkedTextSnapshot() -> MarkedTextLocalSnapshot? {
        let range = markedRange()
        guard range.location != NSNotFound,
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString,
              range.location >= 0,
              NSMaxRange(range) <= storage.length
        else { return nil }
        let prefixStart = max(0, range.location - MarkedTextLocalSnapshot.contextWindow)
        let suffixStart = NSMaxRange(range)
        let suffixLen = min(MarkedTextLocalSnapshot.contextWindow, storage.length - suffixStart)
        return MarkedTextLocalSnapshot(
            range: range,
            markedText: storage.substring(with: range),
            totalUTF16Length: storage.length,
            prefixSlice: storage.substring(with: NSRange(location: prefixStart, length: range.location - prefixStart)),
            suffixSlice: storage.substring(with: NSRange(location: suffixStart, length: suffixLen))
        )
    }

    private func restoreMarkedTextIfInputContextDiscarded(_ snapshot: MarkedTextLocalSnapshot?, after event: NSEvent) {
        guard let snapshot,
              !hasMarkedText(),
              let storage = (textContentManager as? NSTextContentStorage)?.textStorage?.mutableString,
              let replacementLength = matchedDiscardedReplacementLength(
                  in: storage, snapshot: snapshot, event: event
              )
        else { return }
        let replacementRange = NSRange(location: snapshot.range.location, length: replacementLength)
        textSelection = replacementRange
        guard !snapshot.markedText.isEmpty else { return }
        super.insertText(snapshot.markedText, replacementRange: replacementRange)
    }

    private func matchedDiscardedReplacementLength(
        in storage: NSMutableString, snapshot: MarkedTextLocalSnapshot, event: NSEvent
    ) -> Int? {
        let strays: [String] = switch event.keyCode {
        case 36, 76: ["\n", "\r"]
        case 49: [" "]
        default: []
        }
        let baseLength = snapshot.totalUTF16Length - snapshot.range.length
        let prefixLen = (snapshot.prefixSlice as NSString).length
        let suffixLen = (snapshot.suffixSlice as NSString).length
        for replacement in [""] + strays {
            let repLen = replacement.utf16.count
            guard storage.length == baseLength + repLen else { continue }
            let repRange = NSRange(location: snapshot.range.location, length: repLen)
            let prefixStart = snapshot.range.location - prefixLen
            let suffixStart = NSMaxRange(repRange)
            guard prefixStart >= 0,
                  NSMaxRange(repRange) <= storage.length,
                  suffixStart + suffixLen <= storage.length,
                  ExactSourceText.matches(storage.substring(with: repRange), replacement),
                  ExactSourceText.matches(
                      storage.substring(with: NSRange(location: prefixStart, length: prefixLen)), snapshot.prefixSlice
                  ),
                  ExactSourceText.matches(
                      storage.substring(with: NSRange(location: suffixStart, length: suffixLen)), snapshot.suffixSlice
                  )
            else { continue }
            return repLen
        }
        return nil
    }
}

// MARK: - Pasteboard Image Asset Extraction

extension MarkdownSTTextView {
    private static let pngPasteboardType = NSPasteboard.PasteboardType("public.png")

    static func imageAssets(from pasteboard: NSPasteboard) -> [EditorImageAsset] {
        let fileURLs = imageFileURLs(from: pasteboard)
        if !fileURLs.isEmpty { return fileURLs.map(EditorImageAsset.file) }
        if let pngData = pasteboard.data(forType: .png) ?? pasteboard.data(forType: pngPasteboardType) {
            return [.data(pngData, suggestedFilename: "image.png")]
        }
        if let tiff = pasteboard.data(forType: .tiff) {
            if let source = CGImageSourceCreateWithData(tiff as CFData, nil),
               CGImageSourceGetType(source) == UTType.tiff.identifier as CFString,
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
               let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0
            {
                return [.tiff(tiff, fallbackText: pasteboard.string(forType: .string))]
            }
            if pasteboard.availableType(from: [.string]) != nil { return [] }
        }
        return NSImage(pasteboard: pasteboard)?.tiffRepresentation.map {
            [.tiff($0, fallbackText: pasteboard.string(forType: .string))]
        } ?? []
    }

    static func imageFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let objects = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ?? []
        return objects
            .compactMap { ($0 as? URL) ?? ($0 as? NSURL)?.absoluteURL }
            .filter { $0.isFileURL && UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
    }
}
