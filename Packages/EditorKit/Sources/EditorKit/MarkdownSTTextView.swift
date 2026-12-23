import AppKit
import ImageIO
import STTextView
import UniformTypeIdentifiers

@MainActor
final class MarkdownSTTextView: STTextView {
    let inputUndo = EditorInputUndo()
    override var isEditable: Bool {
        didSet {
            guard !isEditable, hasMarkedText() else { return }
            if let coordinator = textDelegate as? MarkdownTextViewCoordinator {
                coordinator.cancelReadOnlyComposition(in: self)
            } else {
                unmarkText()
            }
        }
    }

    override var inputContext: NSTextInputContext? {
        isEditable ? super.inputContext : nil
    }

    var pasteHandler: ((MarkdownSTTextView, NSPasteboard) -> Bool)?
    var imageFileDropHandler: ((MarkdownSTTextView, [URL]) -> Bool)?
    var windowAttachmentHandler: ((MarkdownSTTextView) -> Void)?
    private(set) var isSuppressingIntermediateMarkedTextRemoval = false
    /// The current insertText call commits marked text, which is always one replacement.
    private(set) var isCommittingMarkedText = false
    private var markedTextReplacementRange: NSRange?
    private var isMarkedTextReplacementRangeConfirmed = false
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

    override func keyDown(with event: NSEvent) {
        if Self.shouldReserveMarkedTextKeyForInputContext(event, hasMarkedText: hasMarkedText()) {
            let markedSnapshot = markedTextSnapshot()
            if let inputContext {
                inputUndo.perform { _ = inputContext.handleEvent(event) }
                restoreMarkedTextIfInputContextDiscarded(markedSnapshot, after: event)
            }
            return
        }

        inputUndo.perform { super.keyDown(with: event) }
    }

    /// Escape closes the find bar when nothing more local owns it.
    ///
    /// Order matters and is deliberately conservative. An active IME composition and an open
    /// completion list are both *more* local than the find bar, so they keep `super`'s
    /// behaviour. Only when neither applies does the find hook get a chance, and when the hook
    /// declines (no bar open) `super` still runs — STTextView opens the completion list on
    /// Escape, and that must not regress.
    override func cancelOperation(_ sender: Any?) {
        guard !hasMarkedText(), !isCompletionActive else {
            super.cancelOperation(sender)
            return
        }
        if EditorFindActionHooks.cancelFind?(window) == true {
            return
        }
        super.cancelOperation(sender)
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

    private func insertNativeText(_ string: Any, replacementRange: NSRange) {
        if replacementRange == .notFound, hasMultipleTextRanges, !isCommittingMarkedText {
            performDirectEdit { super.insertText(string, replacementRange: replacementRange) }
        } else {
            inputUndo.perform { super.insertText(string, replacementRange: replacementRange) }
        }
    }

    private func markedTextSnapshot() -> MarkedTextSnapshot? {
        let range = markedRange()
        guard range.location != NSNotFound,
              let fullText = plainText(),
              let markedText = markedTextPlainString(in: range)
        else {
            return nil
        }

        return MarkedTextSnapshot(range: range, markedText: markedText, fullText: fullText)
    }

    private func restoreMarkedTextIfInputContextDiscarded(_ snapshot: MarkedTextSnapshot?, after event: NSEvent) {
        guard let snapshot,
              !hasMarkedText(),
              let currentText = plainText(),
              let replacementLength = discardedReplacementLength(
                  currentText: currentText,
                  snapshot: snapshot,
                  event: event
              )
        else {
            return
        }

        let replacementRange = NSRange(location: snapshot.range.location, length: replacementLength)
        textSelection = replacementRange
        guard !snapshot.markedText.isEmpty else {
            return
        }

        insertNativeText(snapshot.markedText, replacementRange: replacementRange)
    }

    private func discardedReplacementLength(
        currentText: String,
        snapshot: MarkedTextSnapshot,
        event: NSEvent
    ) -> Int? {
        Self.discardedReplacementLength(
            currentText: currentText,
            fullText: snapshot.fullText,
            markedRange: snapshot.range,
            strayReplacements: Self.strayReplacementStrings(forReservedMarkedTextKey: event)
        )
    }

    /// The length of what replaced the marked text when the input context dropped it, or nil
    /// when the text changed in any other way. A normal commit differs in length or in the
    /// replaced units, so those are checked before any copy of the document is built.
    static func discardedReplacementLength(
        currentText: String,
        fullText: String,
        markedRange: NSRange,
        strayReplacements: [String]
    ) -> Int? {
        let current = currentText as NSString
        let lengthWithoutMarkedText = (fullText as NSString).length - markedRange.length
        for replacement in [""] + strayReplacements {
            let replacementRange = NSRange(location: markedRange.location, length: replacement.utf16.count)
            guard current.length == lengthWithoutMarkedText + replacementRange.length,
                  NSMaxRange(replacementRange) <= current.length,
                  current.substring(with: replacementRange) == replacement,
                  let expected = fullText.replacing(range: markedRange, with: replacement),
                  expected == currentText
            else {
                continue
            }
            return replacementRange.length
        }

        return nil
    }

    private static func strayReplacementStrings(forReservedMarkedTextKey event: NSEvent) -> [String] {
        switch event.keyCode {
        case 36, 76:
            ["\n", "\r"]
        case 49:
            [" "]
        default:
            []
        }
    }

    private func markedTextPlainString(in range: NSRange) -> String? {
        guard let textStorage = (textContentManager as? NSTextContentStorage)?.textStorage,
              range.location >= 0,
              NSMaxRange(range) <= textStorage.length
        else {
            return nil
        }

        return (textStorage.string as NSString).substring(with: range)
    }

    private func plainText() -> String? {
        (textContentManager as? NSTextContentStorage)?.textStorage?.string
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

    @objc override func paste(_ sender: Any?) {
        guard canPerformDirectEdit else { return }
        if pasteHandler?(self, .general) == true {
            return
        }

        super.paste(sender)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canPerformDirectEdit else { return [] }
        if !Self.imageFileURLs(from: sender.draggingPasteboard).isEmpty {
            return imageFileDropHandler == nil ? [] : .copy
        }

        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canPerformDirectEdit else { return [] }
        if !Self.imageFileURLs(from: sender.draggingPasteboard).isEmpty {
            guard imageFileDropHandler != nil else { return [] }
            _ = super.draggingUpdated(sender)
            return .copy
        }

        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard canPerformDirectEdit else { return false }
        let imageURLs = Self.imageFileURLs(from: sender.draggingPasteboard)
        guard !imageURLs.isEmpty else {
            return super.performDragOperation(sender)
        }

        _ = super.draggingUpdated(sender)
        return imageFileDropHandler?(self, imageURLs) == true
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

/// Caret edge-snapping for the non-user-facing WYSIWYG development hook.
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

private struct MarkedTextSnapshot {
    let range: NSRange
    let markedText: String
    let fullText: String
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

    static func shouldReserveMarkedTextKeyForInputContext(_ event: NSEvent, hasMarkedText: Bool) -> Bool {
        guard event.type == .keyDown,
              hasMarkedText,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        else {
            return false
        }

        let imeSelectionKeys: Set<UInt16> = [36, 49, 76]
        return imeSelectionKeys.contains(event.keyCode)
    }

    static func imageAssets(from pasteboard: NSPasteboard) -> [EditorImageAsset] {
        let fileURLs = imageFileURLs(from: pasteboard)
        if !fileURLs.isEmpty {
            return fileURLs.map(EditorImageAsset.file)
        }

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
        let objects = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) ?? []

        return objects
            .compactMap { object -> URL? in
                if let url = object as? URL {
                    return url
                }
                return (object as? NSURL)?.absoluteURL
            }
            .filter(isImageFileURL)
    }

    private static func isImageFileURL(_ url: URL) -> Bool {
        guard url.isFileURL,
              let type = UTType(filenameExtension: url.pathExtension)
        else {
            return false
        }
        return type.conforms(to: .image)
    }

    private static let pngPasteboardType = NSPasteboard.PasteboardType("public.png")
}

private extension String {
    func replacing(range: NSRange, with replacement: String) -> String? {
        let nsString = self as NSString
        guard range.location >= 0,
              NSMaxRange(range) <= nsString.length
        else {
            return nil
        }

        return nsString.replacingCharacters(in: range, with: replacement)
    }
}
