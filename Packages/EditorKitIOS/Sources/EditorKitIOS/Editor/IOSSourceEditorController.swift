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

    /// Line numbers are presentation only. Source, selection, and statistics ignore them.
    public var showsLineNumbers = true {
        didSet { if showsLineNumbers != oldValue { applyLineNumberChrome() } }
    }

    public var onViewportLine: ((Int) -> Void)?, onHighlightApplied: ((Int) -> Void)?

    let scheduler: IOSHighlightScheduler, syntaxTokenizer: (any MarkdownSyntaxTokenizing)?
    let cacheTrimmer = IOSTextElementCacheTrimmer()
    /// `.unspecified` follows the host. Light and dark are explicit so dynamic
    /// colors cannot inherit the opposite system appearance.
    var forcedInterfaceStyle: UIUserInterfaceStyle = .unspecified, lineIndex = IOSSourceLineIndex(text: "")
    var installation: IOSSourceEditorDocumentBinding?, observations: [IOSSourceEditorObservation] = []
    var selectionGeneration: UInt64 = 0, presentationGeneration: UInt64 = 0, presentationFloor: UInt64 = 0
    var lastSelection = NSRange(0, 0), lastSelectionViewport = NSRange(NSNotFound, 0), coveredHighlightWindow: NSRange?
    var gutterDigits: Int?, lastViewportLine: Int?
    var typedFenceOpener = TypedFenceOpener()
    var isCommandFocused = false, isMutating = false, isReconciling = false, isAdjustingSelection = false
    var isHostAlive = true, hadMarkedText = false, hasUncountedComposition = false
    var needsBaseStyle = false, needsLineNumberChrome = false
    var beforeNativeMutation: (@MainActor (IOSSourceEditorController) -> Void)?

    public convenience init(syntaxTokenizer: (any MarkdownSyntaxTokenizing)? = nil, theme: IOSEditorTheme = .light) {
        self.init(syntaxTokenizer: syntaxTokenizer, theme: theme) { await IOSHighlightScheduler.productionDebounce() }
    }

    init(
        syntaxTokenizer: (any MarkdownSyntaxTokenizing)?, theme: IOSEditorTheme,
        debounce: @escaping IOSHighlightScheduler.Debounce
    ) {
        self.syntaxTokenizer = syntaxTokenizer
        self.theme = theme
        scheduler = IOSHighlightScheduler(debounce: debounce)
        super.init()
        textView.editor = self
        textView.delegate = self
        // Every storage edit (typing, marked text, autocorrect, undo, programmatic
        // replacement) updates the line index here, from the edit TextKit reports.
        NotificationCenter.default.addObserver(
            self, selector: #selector(textStorageDidProcessEditing(_:)),
            name: NSTextStorage.didProcessEditingNotification, object: textView.textStorage
        )
        applyThemeChrome()
        applyLineNumberChrome()
    }

    public var isTextKit2: Bool {
        textView.isTextKit2
    }

    public func captureSnapshot() -> IOSSourceEditorSnapshot? {
        guard isHostAlive, textView.isTextKit2, let cur = installation else { return nil }
        return IOSSourceEditorSnapshot(
            bindingID: cur.bindingID, revision: currentRevision(cur), document: cur.session.snapshot,
            selection: textView.selectedRange, visibleRange: IOSViewport.visibleUTF16Range(in: textView),
            selectionGeneration: selectionGeneration, accessGeneration: cur.accessGeneration,
            hasMarkedText: textView.markedTextRange != nil, canWrite: cur.canWrite, isFocused: isCommandFocused
        )
    }

    public func attach(_ binding: IOSSourceEditorDocumentBinding) {
        guard isHostAlive, textView.isTextKit2 else { return }
        if let old = installation {
            observations.forEach { $0.handler?(.detached(documentID: old.identity, bindingID: old.bindingID)) }
        }
        fenceInstallation()
        installation = binding
        isCommandFocused = false
        let src = textView.textStorage.mutableString
        if !ExactSourceText.matches(storage: src, source: binding.session.text) {
            replaceWholeBuffer(binding.session.text, resetSelection: true)
        } else {
            lineIndex = IOSSourceLineIndex(utf16: src)
            applyLineNumberChrome()
        }
        selectionGeneration = 1
        lastSelection = textView.selectedRange
        emitSnapshot()
        scheduleHighlight()
    }

    public func detach(expected identity: IOSDocumentIdentity, bindingID: UUID) {
        guard let cur = installation, cur.identity == identity, cur.bindingID == bindingID else { return }
        fenceInstallation()
        installation = nil
        isCommandFocused = false
        observations.forEach { $0.handler?(.detached(documentID: identity, bindingID: bindingID)) }
    }

    public func updateAccess(for identity: IOSDocumentIdentity, bindingID: UUID, generation: UInt64, canWrite: Bool) {
        guard let cur = installation, cur.identity == identity, cur.bindingID == bindingID else { return }
        installation = IOSSourceEditorDocumentBinding(
            bindingID: bindingID, identity: identity, session: cur.session, accessGeneration: generation,
            canWrite: canWrite
        )
        emitSnapshot()
    }

    public func updateCommandFocus(for identity: IOSDocumentIdentity, bindingID: UUID, isFocused: Bool) {
        guard let cur = installation, cur.identity == identity, cur.bindingID == bindingID,
              isCommandFocused != isFocused else { return }
        isCommandFocused = isFocused
        emitSnapshot()
    }

    public func observe(_ handler: @escaping @MainActor (IOSSourceEditorEvent) -> Void) -> any IOSObservation {
        let obs = IOSSourceEditorObservation(handler: handler) { [weak self] item in
            self?.observations.removeAll { $0 === item }
        }
        observations.append(obs)
        return obs
    }

    public func setContentVisible(_ visible: Bool) {
        guard visible != isContentVisible else { return }
        isContentVisible = visible
        textView.isHidden = !visible
        if visible {
            scheduler.activate()
            scheduleHighlight()
        } else { scheduler.cancel() }
    }

    /// SwiftUI `updateUIView` must not push text back into the native view.
    public func acceptInterfaceUpdate() {}

    /// `.unspecified` follows the host. Light and dark force the text view and
    /// its gutter, then resolve dynamic colors against that style. Setting
    /// `overrideUserInterfaceStyle` alone does not update this view's traits
    /// before UIKit resolves `.systemBackground` and `.label`.
    public func applyInterfaceStyle(_ style: UIUserInterfaceStyle) {
        guard forcedInterfaceStyle != style else { return }
        forcedInterfaceStyle = style
        for view in [textView as UIView, textView.lineNumberGutter] {
            view.overrideUserInterfaceStyle = style
            if style == .unspecified { view.traitOverrides.remove(UITraitUserInterfaceStyle.self) } else {
                view.traitOverrides.userInterfaceStyle = style
            }
        }
        textView.updateTraitsIfNeeded()
        applyThemeChrome()
    }

    public func topVisibleSourceLine() -> Int {
        let loc = IOSViewport.visibleUTF16Range(in: textView).location
        return lineIndex.oneBasedLine(containingUTF16Offset: loc == NSNotFound ? 0 : loc)
    }

    /// Scrolls the source line to the top of the viewport. Used by typewriter sync.
    public func scrollToSourceLine(_ line: Int) {
        guard isHostAlive, textView.isTextKit2 else { return }
        let off = lineIndex.utf16Offset(forOneBasedLine: min(max(line, 1), max(lineIndex.lineCount, 1)))
        guard let fragY = textView.contentY(forUTF16Offset: off) else { return }
        // Fragment frames are in text-container coordinates; the content offset that puts
        // the line at the top of the visible area adds the container inset and starts at
        // the negative top inset (under the navigation bar), like the gutter.
        let target = Self.scrollTarget(
            fragmentY: fragY, containerInsetTop: textView.textContainerInset.top,
            adjustedInset: textView.adjustedContentInset,
            contentHeight: textView.contentSize.height, boundsHeight: textView.bounds.height
        )
        let curOff = textView.contentOffset
        if abs(curOff.y - target) > 0.5 { textView.setContentOffset(CGPoint(x: curOff.x, y: target), animated: false) }
    }

    nonisolated static func scrollTarget(
        fragmentY: CGFloat, containerInsetTop: CGFloat, adjustedInset: UIEdgeInsets,
        contentHeight: CGFloat, boundsHeight: CGFloat
    ) -> CGFloat {
        let low = -adjustedInset.top, high = max(low, contentHeight - boundsHeight + adjustedInset.bottom)
        return fragmentY > 0 ? min(max(low, fragmentY + containerInsetTop - adjustedInset.top), high) : low
    }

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
        typedFenceOpener.selectionDidChange(to: range)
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
        textView === self.textView && ((isMutating || isReconciling) || !consumeReplacement(text, range: range))
    }

    public func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === textView, textView.viewportOverride == nil, !isReconciling else { return }
        textView.lineNumberGutter.setNeedsDisplay()
        noteViewportLine()
        let vp = IOSViewport.visibleUTF16Range(in: textView)
        guard vp != lastSelectionViewport else { return }
        lastSelectionViewport = vp
        cacheTrimmer.visibleRangeDidChange(vp, in: textView) { [weak self] in
            self.map { $0.isHostAlive && !$0.isMutating && !$0.isReconciling } ?? false
        }
        if let cov = coveredHighlightWindow, IOSViewport.contains(cov, vp) { return }
        scheduleHighlight()
    }

    func noteMarkedText(_ marked: Bool) {
        let ended = hadMarkedText && !marked
        hadMarkedText = marked
        guard ended else { return }
        if hasUncountedComposition, let session = installation?.session { scheduleStatisticsRefresh(for: session) }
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

    func currentRevision(_ cur: IOSSourceEditorDocumentBinding) -> IOSDocumentRevision {
        IOSDocumentRevision(documentID: cur.identity, version: cur.session.version)
    }

    func emitSnapshot() {
        if let snap = captureSnapshot() { observations.forEach { $0.handler?(.snapshotChanged(snap)) } }
    }

    func setSelectionSilently(_ range: NSRange) {
        isAdjustingSelection = true
        textView.selectedRange = range
        isAdjustingSelection = false
    }

    func resolvedAppearanceColor(_ color: UIColor) -> UIColor {
        guard forcedInterfaceStyle != .unspecified else { return color }
        let traits = textView.traitCollection.modifyingTraits { $0.userInterfaceStyle = forcedInterfaceStyle }
        var baked = color, rd: CGFloat = 0, gr: CGFloat = 0, bl: CGFloat = 0, al: CGFloat = 0
        traits.performAsCurrent {
            let res = color.resolvedColor(with: traits)
            if res.getRed(&rd, green: &gr, blue: &bl, alpha: &al) {
                baked = UIColor(red: rd, green: gr, blue: bl, alpha: al)
            } else if res.getWhite(&rd, alpha: &al) {
                baked = UIColor(white: rd, alpha: al)
            } else { baked = UIColor(cgColor: res.cgColor) }
        }
        return baked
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

    var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: theme.baseFont, .foregroundColor: resolvedAppearanceColor(theme.baseColor)]
    }

    /// Plain paragraphs and new typing use the theme. Syntax paint runs after
    /// this and only restyles token ranges. Source, undo, and marked text stay.
    func applyBaseTextStyle() {
        needsBaseStyle = false
        isReconciling = true
        defer { isReconciling = false }
        textView.preservingViewport(suppressUndo: true) {
            let style = baseAttributes
            let storage = textView.textStorage
            var editing = false
            storage.restyle(NSRange(0, storage.length), style: style, clearOwned: false, editing: &editing)
            if editing { storage.endEditing() }
            textView.font = theme.baseFont
            textView.textColor = style[.foregroundColor] as? UIColor
            textView.typingAttributes.merge(style) { _, base in base }
        }
    }

    /// The session owns the count and its 300 ms pause, as on macOS: a newer edit cancels it,
    /// and it keeps running for its document when the editor detaches or closes. While text
    /// is marked (a Zhuyin composition), counting waits until the composition ends.
    func scheduleStatisticsRefresh(for session: DocumentSession, force: Bool = false) {
        if !force, textView.markedTextRange != nil {
            hasUncountedComposition = true
            return
        }
        hasUncountedComposition = false
        session.scheduleStatisticsRefreshAfterEdit { [weak self] counted in
            if let self, installation?.session === counted { emitSnapshot() }
        }
    }

    func noteViewportLine() {
        let line = topVisibleSourceLine()
        if line != lastViewportLine {
            lastViewportLine = line
            onViewportLine?(line)
        }
    }
}
