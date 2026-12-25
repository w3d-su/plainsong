import MarkdownCore
import SyntaxKit
import UIKit

/// Native UITextView writer. Authoring and image mutations enter only through `apply`.
@MainActor
public final class IOSSourceEditorController: NSObject, IOSSourceEditorBinding, UITextViewDelegate {
    public let textView = IOSMarkdownTextView()
    public private(set) var isContentVisible = true
    public var theme: IOSEditorTheme {
        didSet { applyThemeChrome() }
    }

    public var showsLineNumbers = true {
        didSet { if showsLineNumbers != oldValue { applyLineNumberChrome() } }
    }

    public var onViewportLine: ((Int) -> Void)?
    public var onHighlightApplied: ((Int) -> Void)?

    var forcedInterfaceStyle: UIUserInterfaceStyle = .unspecified
    let scheduler: IOSHighlightScheduler
    let syntaxTokenizer: (any MarkdownSyntaxTokenizing)?
    var installation: IOSSourceEditorDocumentBinding?
    var observations: [IOSSourceEditorObservation] = []
    var selectionGeneration: UInt64 = 0
    var lastSelection = NSRange(location: 0, length: 0)
    var isCommandFocused = false
    var isMutating = false
    var isReconciling = false
    var isAdjustingSelection = false
    var isHostAlive = true
    var hadMarkedText = false
    var hasUncountedComposition = false
    var presentationGeneration: UInt64 = 0
    var presentationFloor: UInt64 = 0
    var lastSelectionViewport = NSRange(location: NSNotFound, length: 0)
    var coveredHighlightWindow: NSRange?
    var beforeNativeMutation: (@MainActor (IOSSourceEditorController) -> Void)?
    var needsBaseStyle = false
    var needsLineNumberChrome = false
    var lineIndex = IOSSourceLineIndex(text: "")
    var gutterDigits: Int?
    var lastViewportLine: Int?
    let cacheTrimmer = IOSTextElementCacheTrimmer()

    public convenience init(
        syntaxTokenizer: (any MarkdownSyntaxTokenizing)? = nil,
        theme: IOSEditorTheme = .light
    ) {
        self.init(
            syntaxTokenizer: syntaxTokenizer,
            theme: theme,
            debounce: { @Sendable in await IOSHighlightScheduler.productionDebounce() }
        )
    }

    init(
        syntaxTokenizer: (any MarkdownSyntaxTokenizing)?,
        theme: IOSEditorTheme,
        debounce: @escaping IOSHighlightScheduler.Debounce
    ) {
        self.syntaxTokenizer = syntaxTokenizer
        self.theme = theme
        scheduler = IOSHighlightScheduler(debounce: debounce)
        super.init()
        textView.editor = self
        textView.delegate = self
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(textStorageDidProcessEditing(_:)),
            name: NSTextStorage.didProcessEditingNotification,
            object: textView.textStorage
        )
        applyThemeChrome()
        applyLineNumberChrome()
    }

    public var isTextKit2: Bool {
        textView.isTextKit2
    }

    public func captureSnapshot() -> IOSSourceEditorSnapshot? {
        guard isHostAlive, textView.isTextKit2, let installation else { return nil }
        return IOSSourceEditorSnapshot(
            bindingID: installation.bindingID,
            revision: currentRevision(installation),
            document: installation.session.snapshot,
            selection: textView.selectedRange,
            visibleRange: IOSViewport.visibleUTF16Range(in: textView),
            selectionGeneration: selectionGeneration,
            accessGeneration: installation.accessGeneration,
            hasMarkedText: textView.markedTextRange != nil,
            canWrite: installation.canWrite,
            isFocused: isCommandFocused
        )
    }

    public func attach(_ binding: IOSSourceEditorDocumentBinding) {
        guard isHostAlive, textView.isTextKit2 else { return }
        if let installation {
            emit(.detached(documentID: installation.identity, bindingID: installation.bindingID))
        }
        fenceInstallation()
        installation = binding
        isCommandFocused = false
        installInitialText(binding.session.text)
        selectionGeneration = 1
        lastSelection = textView.selectedRange
        emitSnapshot()
        scheduleHighlight()
    }

    public func detach(expected identity: IOSDocumentIdentity, bindingID: UUID) {
        guard let installation, installation.identity == identity, installation.bindingID == bindingID else { return }
        fenceInstallation()
        self.installation = nil
        isCommandFocused = false
        emit(.detached(documentID: identity, bindingID: bindingID))
    }

    public func updateAccess(
        for identity: IOSDocumentIdentity, bindingID: UUID, generation: UInt64, canWrite: Bool
    ) {
        guard let installation, installation.identity == identity, installation.bindingID == bindingID else { return }
        self.installation = IOSSourceEditorDocumentBinding(
            bindingID: installation.bindingID, identity: installation.identity,
            session: installation.session, accessGeneration: generation, canWrite: canWrite
        )
        emitSnapshot()
    }

    public func updateCommandFocus(for identity: IOSDocumentIdentity, bindingID: UUID, isFocused: Bool) {
        guard let installation, installation.identity == identity, installation.bindingID == bindingID,
              isCommandFocused != isFocused
        else { return }
        isCommandFocused = isFocused
        emitSnapshot()
    }

    public func observe(_ handler: @escaping @MainActor (IOSSourceEditorEvent) -> Void) -> any IOSObservation {
        let observation = IOSSourceEditorObservation(handler: handler) { [weak self] cancelled in
            self?.observations.removeAll { $0 === cancelled }
        }
        observations.append(observation)
        return observation
    }

    public func setContentVisible(_ visible: Bool) {
        guard visible != isContentVisible else { return }
        isContentVisible = visible
        textView.isHidden = !visible
        if visible {
            scheduler.activate()
            scheduleHighlight()
        } else {
            scheduler.cancel()
        }
    }

    public func acceptInterfaceUpdate() {}

    public func applyInterfaceStyle(_ style: UIUserInterfaceStyle) {
        guard forcedInterfaceStyle != style else { return }
        forcedInterfaceStyle = style
        textView.installInterfaceStyle(style)
        textView.updateTraitsIfNeeded()
        applyThemeChrome()
    }

    public func topVisibleSourceLine() -> Int {
        let range = IOSViewport.visibleUTF16Range(in: textView)
        return lineIndex.oneBasedLine(containingUTF16Offset: range.location == NSNotFound ? 0 : range.location)
    }

    public func scrollToSourceLine(_ line: Int) {
        guard isHostAlive, textView.isTextKit2 else { return }
        let offset = lineIndex.utf16Offset(forOneBasedLine: min(max(line, 1), max(lineIndex.lineCount, 1)))
        guard let fragmentY = textView.contentY(forUTF16Offset: offset) else { return }
        let target = Self.scrollTarget(
            fragmentY: fragmentY, containerInsetTop: textView.textContainerInset.top,
            adjustedInset: textView.adjustedContentInset,
            contentHeight: textView.contentSize.height, boundsHeight: textView.bounds.height
        )
        if abs(textView.contentOffset.y - target) > 0.5 {
            textView.setContentOffset(CGPoint(x: textView.contentOffset.x, y: target), animated: false)
        }
    }

    nonisolated static func scrollTarget(
        fragmentY: CGFloat, containerInsetTop: CGFloat, adjustedInset: UIEdgeInsets,
        contentHeight: CGFloat, boundsHeight: CGFloat
    ) -> CGFloat {
        let minimum = -adjustedInset.top
        let maximum = max(minimum, contentHeight - boundsHeight + adjustedInset.bottom)
        return fragmentY > 0 ? min(max(minimum, fragmentY + containerInsetTop - adjustedInset.top), maximum) : minimum
    }
}

extension IOSSourceEditorController {
    // MARK: - UITextViewDelegate

    public func textViewDidChange(_ textView: UITextView) {
        guard textView === self.textView, !isReconciling, !isMutating else { return }
        noteMarkedText(textView.markedTextRange != nil)
        applyLineNumberChrome()
        publishCurrentText()
        coveredHighlightWindow = nil
        scheduleHighlight()
        emitSnapshot()
        noteViewportLine()
    }

    public func textViewDidChangeSelection(_ textView: UITextView) {
        guard textView === self.textView else { return }
        noteMarkedText(textView.markedTextRange != nil)
        let range = textView.selectedRange
        if isMutating || isReconciling || isAdjustingSelection {
            lastSelection = range
            return
        }
        self.textView.lineNumberGutter.setNeedsDisplay()
        guard range != lastSelection else { return }
        lastSelection = range
        selectionGeneration &+= 1
        emitSnapshot()
    }

    public func textView(
        _ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String
    ) -> Bool {
        guard textView === self.textView else { return false }
        return (isMutating || isReconciling) ? true : !consumeReplacement(text, range: range)
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === textView, textView.viewportOverride == nil, !isReconciling else { return }
        textView.lineNumberGutter.setNeedsDisplay()
        noteViewportLine()
        let viewport = IOSViewport.visibleUTF16Range(in: textView)
        guard viewport != lastSelectionViewport else { return }
        lastSelectionViewport = viewport
        cacheTrimmer.visibleRangeDidChange(viewport, in: textView) { [weak self] in
            guard let self else { return false }
            return isHostAlive && !isMutating && !isReconciling
        }
        if let covered = coveredHighlightWindow, IOSViewport.contains(covered, viewport) { return }
        scheduleHighlight()
    }

    // MARK: - Internal Helpers

    func noteMarkedText(_ marked: Bool) {
        let ended = hadMarkedText && !marked
        hadMarkedText = marked
        guard ended else { return }
        countStatisticsAfterComposition()
        if needsBaseStyle {
            applyBaseTextStyle()
            raisePresentationFloor()
        }
        if needsLineNumberChrome { applyLineNumberChrome() }
        scheduleHighlight()
    }

    func noteViewportChanged() {
        coveredHighlightWindow = nil
        scheduleHighlight()
    }

    func currentRevision(_ installation: IOSSourceEditorDocumentBinding) -> IOSDocumentRevision {
        IOSDocumentRevision(documentID: installation.identity, version: installation.session.version)
    }

    func emitSnapshot() {
        if let snapshot = captureSnapshot() { emit(.snapshotChanged(snapshot)) }
    }

    func emit(_ event: IOSSourceEditorEvent) {
        for observation in observations {
            observation.emit(event)
        }
    }

    func resolvedAppearanceColor(_ color: UIColor) -> UIColor {
        guard forcedInterfaceStyle != .unspecified else { return color }
        let traits = textView.traitCollection.modifyingTraits { $0.userInterfaceStyle = forcedInterfaceStyle }
        var baked = color
        traits.performAsCurrent { baked = Self.staticColor(color.resolvedColor(with: traits)) }
        return baked
    }

    private static func staticColor(_ color: UIColor) -> UIColor {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        if color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
            return UIColor(red: red, green: green, blue: blue, alpha: alpha)
        }
        var white: CGFloat = 0
        if color.getWhite(&white, alpha: &alpha) { return UIColor(white: white, alpha: alpha) }
        return UIColor(cgColor: color.cgColor)
    }

    func applyThemeChrome() {
        textView.backgroundColor = resolvedAppearanceColor(theme.background)
        applyLineNumberChrome()
        coveredHighlightWindow = nil
        if textView.markedTextRange != nil {
            needsBaseStyle = true
            raisePresentationFloor()
            return
        }
        applyBaseTextStyle()
        raisePresentationFloor()
        scheduleHighlight()
    }

    func applyBaseTextStyle() {
        needsBaseStyle = false
        isReconciling = true
        textView.suppressesUndoRegistration = true
        let selected = textView.selectedRange, offset = textView.contentOffset
        defer {
            if textView.selectedRange != selected { textView.selectedRange = selected }
            if textView.contentOffset != offset { textView.contentOffset = offset }
            textView.suppressesUndoRegistration = false
            isReconciling = false
        }
        let storage = textView.textStorage
        let baseColor = resolvedAppearanceColor(theme.baseColor)
        if storage.length > 0 {
            var plain: [NSRange] = []
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.enumerateAttribute(IOSSyntaxAttribute.key, in: fullRange) { value, range, _ in
                if value == nil { plain.append(range) }
            }
            if !plain.isEmpty {
                storage.beginEditing()
                for range in plain {
                    storage.addAttributes([.font: theme.baseFont, .foregroundColor: baseColor], range: range)
                }
                storage.endEditing()
            }
        }
        textView.font = theme.baseFont
        textView.textColor = baseColor
        textView.typingAttributes[.font] = theme.baseFont
        textView.typingAttributes[.foregroundColor] = baseColor
    }

    func scheduleStatisticsRefresh(for session: DocumentSession) {
        if textView.markedTextRange != nil { hasUncountedComposition = true } else { countStatistics(of: session) }
    }

    func countStatisticsAfterComposition() {
        if hasUncountedComposition, let session = installation?.session { countStatistics(of: session) }
    }

    private func countStatistics(of session: DocumentSession) {
        hasUncountedComposition = false
        session.scheduleStatisticsRefreshAfterEdit { [weak self] counted in
            guard let self, installation?.session === counted else { return }
            emitSnapshot()
        }
    }

    func noteViewportLine() {
        let line = topVisibleSourceLine()
        guard line != lastViewportLine else { return }
        lastViewportLine = line
        onViewportLine?(line)
    }

    func installInitialText(_ text: String) {
        isReconciling = true
        defer {
            isReconciling = false
            rebuildLineIndex()
        }
        guard !ExactSourceText.matches(storage: textView.textStorage.mutableString, source: text) else { return }
        IOSNativeTextMutation.replaceBufferWithoutUndo(text, in: textView)
        IOSHighlightPresenter.clearOwnedAttributes(
            in: NSRange(location: 0, length: textView.textStorage.length), of: textView, theme: theme
        )
        textView.selectedRange = NSRange(location: 0, length: 0)
    }
}
