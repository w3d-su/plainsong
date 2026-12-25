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

    public static func dismantleUIView(_ textView: IOSMarkdownTextView, coordinator _: Coordinator) {
        textView.editor?.invalidateHost()
    }
}

/// Source-mode editor surface. TextKit 2 only (never touch `.layoutManager`).
public final class IOSMarkdownTextView: UITextView {
    weak var editor: IOSSourceEditorController?
    var viewportOverride: NSRange?
    var suppressesUndoRegistration = false
    let lineNumberGutter = IOSLineNumberGutterView()
    private(set) var baseTextContainerInset = UIEdgeInsets.zero
    private(set) var lineNumberGutterWidth: CGFloat = 0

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
        let outdent = UIKeyCommand(
            input: "\t", modifierFlags: .shift, action: #selector(performOutdentFromKeyCommand)
        )
        outdent.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [outdent]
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
        if markedTextRange == nil, editor?.consumeReplacement(text, range: selectedRange) == true {
            return
        }
        super.insertText(text)
    }

    @objc private func performOutdentFromKeyCommand() {
        editor?.performOutdent()
    }

    func installInterfaceStyle(_ style: UIUserInterfaceStyle) {
        for view in [self as UIView, lineNumberGutter] {
            view.overrideUserInterfaceStyle = style
            if style == .unspecified {
                view.traitOverrides.remove(UITraitUserInterfaceStyle.self)
            } else {
                view.traitOverrides.userInterfaceStyle = style
            }
        }
    }

    func applyLineNumberGutter(width: CGFloat, background: UIColor) {
        let nextWidth = max(0, width)
        let hidden = nextWidth <= 0
        let changed = abs(lineNumberGutterWidth - nextWidth) > 0.5 || lineNumberGutter.isHidden != hidden
        lineNumberGutterWidth = nextWidth
        lineNumberGutter.backgroundColor = background
        lineNumberGutter.isHidden = hidden
        if changed {
            let selected = selectedRange
            let offset = contentOffset
            textContainerInset.left = baseTextContainerInset.left + nextWidth
            if selectedRange != selected { selectedRange = selected }
            if contentOffset != offset { contentOffset = offset }
            setNeedsLayout()
        }
        lineNumberGutter.setNeedsDisplay()
    }

    func contentY(forUTF16Offset offset: Int) -> CGFloat? {
        guard let manager = textLayoutManager, let content = manager.textContentManager else { return nil }
        let doc = content.documentRange
        let length = content.offset(from: doc.location, to: doc.endLocation)
        guard length >= 0,
              let location = content.location(doc.location, offsetBy: min(max(offset, 0), length))
        else { return nil }
        var minY: CGFloat?
        manager.enumerateTextLayoutFragments(from: location, options: [.ensuresLayout]) { fragment in
            minY = fragment.layoutFragmentFrame.minY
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

    func discardHistoryAfterReplay() {
        guard let manager = undoManager else { return }
        let name: Notification.Name = manager.isUndoing ? .NSUndoManagerDidUndoChange : .NSUndoManagerDidRedoChange
        let center = NotificationCenter.default
        center.removeObserver(self, name: name, object: manager)
        center.addObserver(self, selector: #selector(discardStaleHistory), name: name, object: manager)
    }

    @objc private func discardStaleHistory(_ notification: Notification) {
        guard let manager = notification.object as? UndoManager else { return }
        NotificationCenter.default.removeObserver(self, name: notification.name, object: manager)
        manager.removeAllActions()
    }
}

enum IOSTextRanges {
    static func substring(_ text: NSString, range: NSRange) -> String? {
        range.fits(inUTF16Length: text.length) ? text.substring(with: range) : nil
    }

    static func clamped(_ range: NSRange, length: Int) -> NSRange {
        guard length > 0 else { return NSRange(location: 0, length: 0) }
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }

    @MainActor
    static func textRange(for range: NSRange, in textView: UITextView) -> UITextRange? {
        guard let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
              let end = textView.position(from: start, offset: range.length)
        else { return nil }
        return textView.textRange(from: start, to: end)
    }

    static func nsRange(for textRange: NSTextRange, content: NSTextContentManager?) -> NSRange? {
        guard let content else { return nil }
        let origin = content.documentRange.location
        let start = content.offset(from: origin, to: textRange.location)
        let end = content.offset(from: origin, to: textRange.endLocation)
        return start >= 0 && end >= start ? NSRange(location: start, length: end - start) : nil
    }
}

extension MarkdownEditCommand {
    var undoActionName: String {
        switch self {
        case .insertNewline: "New Line"
        case let .insertTab(backwards): backwards ? "Outdent" : "Indent"
        case .type: "Typing"
        case .toggleCheckbox: "Checkbox"
        case .formatTable: "Format Table"
        case .format: "Format"
        }
    }
}
