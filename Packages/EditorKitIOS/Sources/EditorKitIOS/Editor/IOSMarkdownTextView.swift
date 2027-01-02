import MarkdownCore
import SwiftUI
import UIKit

/// Hosts the existing UITextView; parents hide it in place to keep undo, selection, and marked text.
public struct IOSMarkdownEditorRepresentable: UIViewRepresentable {
    public let controller: IOSSourceEditorController
    public init(controller: IOSSourceEditorController) {
        self.controller = controller
    }

    public func makeUIView(context _: Context) -> IOSMarkdownTextView {
        controller.textView
    }

    public func updateUIView(_: IOSMarkdownTextView, context _: Context) {
        controller.acceptInterfaceUpdate()
    }

    public static func dismantleUIView(_ view: IOSMarkdownTextView, coordinator _: Coordinator) {
        view.editor?.invalidateHost()
    }
}

/// Source-mode editor surface. TextKit 2 only (never touch `.layoutManager`).
public final class IOSMarkdownTextView: UITextView {
    weak var editor: IOSSourceEditorController?
    private var nativeInsertion: (range: NSRange, text: String)?, deletionEnd: Int?
    var viewportOverride: NSRange?, suppressesUndoRegistration = false
    let lineNumberGutter = IOSLineNumberGutterView()
    private(set) var baseTextContainerInset = UIEdgeInsets.zero, lineNumberGutterWidth: CGFloat = 0

    override public var undoManager: UndoManager? {
        suppressesUndoRegistration ? nil : super.undoManager
    }

    public var isTextKit2: Bool {
        textLayoutManager != nil
    }

    public init() {
        super.init(frame: .zero, textContainer: nil)
        font = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        autocorrectionType = .no
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        backgroundColor = .systemBackground
        textColor = .label
        alwaysBounceVertical = true
        baseTextContainerInset = textContainerInset
        lineNumberGutter.isUserInteractionEnabled = false
        lineNumberGutter.isAccessibilityElement = false
        lineNumberGutter.accessibilityElementsHidden = true
        lineNumberGutter.contentMode = .redraw
        lineNumberGutter.isHidden = true
        addSubview(lineNumberGutter)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: IOSMarkdownTextView, _: UITraitCollection) in
            view.lineNumberGutter.setNeedsDisplay()
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("IOSMarkdownTextView is created in code")
    }

    override public var keyCommands: [UIKeyCommand]? {
        let cmd = UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(performOutdentFromKeyCommand))
        cmd.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [cmd]
    }

    override public func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        if editor?.refusesNativeInput == true {
            editor?.endCompositionAfterRefusedInput()
            return
        }
        super.setMarkedText(markedText, selectedRange: selectedRange)
        editor?.noteMarkedText(markedTextRange != nil || markedText?.isEmpty == false)
    }

    override public func unmarkText() {
        super.unmarkText()
        editor?.noteMarkedText(markedTextRange != nil)
    }

    override public func insertText(_ text: String) {
        if editor?.refusesNativeInput == true {
            editor?.endCompositionAfterRefusedInput()
            return
        }
        if markedTextRange == nil {
            let range = selectedRange
            if editor?.consumeReplacement(text, range: range) == true { return }
            if range.location != NSNotFound { nativeInsertion = (range, text) }
        }
        defer { nativeInsertion = nil }
        super.insertText(text)
    }

    override public func deleteBackward() {
        if markedTextRange == nil, selectedRange.location != NSNotFound {
            deletionEnd = NSMaxRange(selectedRange)
        }
        defer { deletionEnd = nil }
        super.deleteBackward()
    }

    /// UIKit can include the entire unchanged line prefix and terminator in the batch.
    /// Track the actual keystroke for the opener, but keep the batch for the line index.
    func fenceReplacement(in range: NSRange, with text: String, changeInLength: Int) -> (range: NSRange, text: String) {
        if let insertion = nativeInsertion,
           insertion.range.location >= range.location,
           NSMaxRange(insertion.range) <= NSMaxRange(range),
           insertion.text.utf16.count - insertion.range.length == changeInLength
        {
            return insertion
        }
        if let deletionEnd, changeInLength < 0,
           deletionEnd <= NSMaxRange(range), deletionEnd + changeInLength >= range.location
        {
            return (NSRange(location: deletionEnd + changeInLength, length: -changeInLength), "")
        }
        return (range, text)
    }

    @objc private func performOutdentFromKeyCommand() {
        editor?.performOutdent()
    }

    func preservingViewport(suppressUndo: Bool = false, _ body: () -> Void) {
        let sel = selectedRange, off = contentOffset
        if suppressUndo { suppressesUndoRegistration = true }
        body()
        if suppressUndo { suppressesUndoRegistration = false }
        if selectedRange != sel { selectedRange = sel }
        if contentOffset != off { contentOffset = off }
    }

    func applyLineNumberGutter(width: CGFloat, background: UIColor) {
        let next = max(0, width), hidden = next <= 0
        let changed = abs(lineNumberGutterWidth - next) > 0.5 || lineNumberGutter.isHidden != hidden
        lineNumberGutterWidth = next
        lineNumberGutter.backgroundColor = background
        lineNumberGutter.isHidden = hidden
        if changed {
            preservingViewport { textContainerInset.left = baseTextContainerInset.left + next }
            setNeedsLayout()
        }
        lineNumberGutter.setNeedsDisplay()
    }

    /// Y in text-container coordinates for the source offset.
    ///
    /// Enumeration starts at the target location and stops after that fragment.
    /// `ensureLayout` of `document.location ..< location` names the whole prefix, so a
    /// scroll into a long document lays that prefix out on the main thread.
    func contentY(forUTF16Offset offset: Int) -> CGFloat? {
        guard let mgr = textLayoutManager, let content = mgr.textContentManager else { return nil }
        let doc = content.documentRange, len = content.offset(from: doc.location, to: doc.endLocation)
        guard len >= 0, let loc = content.location(doc.location, offsetBy: min(max(offset, 0), len)) else { return nil }
        var minY: CGFloat?
        mgr.enumerateTextLayoutFragments(from: loc, options: [.ensuresLayout]) {
            minY = $0.layoutFragmentFrame.minY
            return false
        }
        return minY
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        guard lineNumberGutterWidth > 0 else { return }
        let frame = CGRect(x: contentOffset.x, y: contentOffset.y, width: lineNumberGutterWidth, height: bounds.height)
        if lineNumberGutter.frame != frame { lineNumberGutter.frame = frame }
        lineNumberGutter.setNeedsDisplay()
    }

    /// Clears the history once the undo or redo in progress has closed its group. Clearing
    /// it from inside the replay would remove the group UIKit is still about to end.
    func discardHistoryAfterReplay() {
        guard let mgr = undoManager else { return }
        let name: Notification.Name = mgr.isUndoing ? .NSUndoManagerDidUndoChange : .NSUndoManagerDidRedoChange
        let center = NotificationCenter.default
        center.removeObserver(self, name: name, object: mgr)
        center.addObserver(self, selector: #selector(discardStaleHistory), name: name, object: mgr)
    }

    @objc private func discardStaleHistory(_ notification: Notification) {
        guard let mgr = notification.object as? UndoManager else { return }
        NotificationCenter.default.removeObserver(self, name: notification.name, object: mgr)
        mgr.removeAllActions()
    }
}

extension NSRange {
    init(_ loc: Int, _ len: Int) {
        self.init(location: loc, length: len)
    }
}

extension NSString {
    func utf16Substring(_ range: NSRange) -> String? {
        range.fits(inUTF16Length: length) ? substring(with: range) : nil
    }
}
