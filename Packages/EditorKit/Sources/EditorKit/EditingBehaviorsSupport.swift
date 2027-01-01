import AppKit
import MarkdownCore
import STTextView

final class EditingBehaviorGuard { var isApplying = false }

enum EditingBehaviorProposal {
    case allowNativeInput, selectionOnly(MarkdownEditResult)
    /// `restoresSelectionOnRedo` is set only for the Format-menu math
    /// commands, whose inner selection differs from STTextView's redo selection.
    case textMutation(MarkdownEditResult, restoresSelectionOnRedo: Bool = false)
}

@MainActor
public final class EditorCommandProxy: ObservableObject {
    fileprivate static let routes = NSMapTable<STTextView, RouteBox>.weakToStrongObjects()
    private weak var textView: STTextView?
    private(set) var fileKind: FileKind = .markdown
    private var performCommand: ((MarkdownEditCommand) -> Void)?
    private var performReplacement: ((EditorTextReplacement) -> Bool)?
    public init() {}
    public func perform(_ command: MarkdownEditCommand) {
        if textView != nil { performCommand?(command) }
    }

    /// Makes `replacement` in the attached editor as a native, undoable edit, the way a Format
    /// command does, and moves the caret to its end. The editor refuses unless it holds the
    /// request's document at its revision with the expected text in place, and nothing else is
    /// changing its text. Returns false when no editor is attached or it refused.
    @discardableResult
    public func replace(_ replacement: EditorTextReplacement) -> Bool {
        textView != nil && performReplacement?(replacement) ?? false
    }

    public func update(fileKind: FileKind) {
        self.fileKind = fileKind
    }

    func attach(
        to textView: STTextView, fileKind: FileKind, performCommand: @escaping (MarkdownEditCommand) -> Void,
        performReplacement: ((EditorTextReplacement) -> Bool)? = nil
    ) {
        self.textView = textView
        self.fileKind = fileKind
        self.performCommand = performCommand
        self.performReplacement = performReplacement
        Self.routes.setObject(RouteBox(performCommand), forKey: textView)
    }

    func detach(from textView: STTextView) {
        guard self.textView === textView else { return }
        self.textView = nil
        performCommand = nil
        performReplacement = nil
        Self.routes.removeObject(forKey: textView)
    }
}

final class MarkdownEditCommandBox: NSObject {
    let command: MarkdownEditCommand
    init(_ command: MarkdownEditCommand) {
        self.command = command
    }
}

private final class RouteBox: NSObject {
    let perform: (MarkdownEditCommand) -> Void
    init(_ perform: @escaping (MarkdownEditCommand) -> Void) {
        self.perform = perform
    }
}

@MainActor
public enum EditorCommandDispatcher {
    public static func perform(_ command: MarkdownEditCommand) {
        NSApp.sendAction(
            #selector(STTextView.plainsongPerformEditCommand(_:)), to: nil, from: MarkdownEditCommandBox(command)
        )
    }
}

@MainActor
extension STTextView {
    @objc func plainsongPerformEditCommand(_ sender: Any?) {
        guard let box = sender as? MarkdownEditCommandBox else { return }
        if let window, !window.isKeyWindow, NSApp?.keyWindow != nil { return }
        EditorCommandProxy.routes.object(forKey: self)?.perform(box.command)
    }
}

@MainActor
enum EditingBehaviorsSupport {
    static func handleProposedChange(
        in textView: STTextView, affectedRange: NSTextRange,
        replacementString: String?, fileKind: FileKind, editingGuard: EditingBehaviorGuard
    ) -> Bool {
        let prop = proposedChange(
            in: textView, affectedRange: affectedRange, replacementString: replacementString,
            fileKind: fileKind, editingGuard: editingGuard
        )
        return apply(prop, to: textView, editingGuard: editingGuard)
    }

    static func proposedChange(
        in textView: STTextView, affectedRange: NSTextRange,
        replacementString: String?, fileKind: FileKind, editingGuard: EditingBehaviorGuard
    ) -> EditingBehaviorProposal {
        guard let rep = replacementString, let cmd = MarkdownEditCommand(typedText: rep, fileKind: fileKind)
        else { return .allowNativeInput }
        let sel = NSRange(affectedRange, in: textView.textContentManager)
        guard sel.location != NSNotFound else { return .allowNativeInput }
        return propose(cmd, selection: sel, in: textView, editingGuard: editingGuard, fileKind: fileKind)
            ?? .allowNativeInput
    }

    static func apply(
        _ proposal: EditingBehaviorProposal, to textView: STTextView, editingGuard: EditingBehaviorGuard
    ) -> Bool {
        switch proposal {
        case .allowNativeInput: return true
        case let .selectionOnly(edit):
            textView.textSelection = edit.newSelection
            return false
        case let .textMutation(edit, redoSel):
            applyEdit(edit, to: textView, editingGuard: editingGuard, restoresSelectionOnRedo: redoSel)
            return false
        }
    }

    static func applyCommand(
        _ command: MarkdownEditCommand, to textView: STTextView,
        editingGuard: EditingBehaviorGuard, fileKind: FileKind = .markdown
    ) {
        if let prop = proposedCommand(command, in: textView, editingGuard: editingGuard, fileKind: fileKind) {
            _ = apply(prop, to: textView, editingGuard: editingGuard)
        }
    }

    static func proposedCommand(
        _ command: MarkdownEditCommand, in textView: STTextView,
        editingGuard: EditingBehaviorGuard, fileKind: FileKind = .markdown
    ) -> EditingBehaviorProposal? {
        propose(
            command, selection: textView.selectedRange(), in: textView, editingGuard: editingGuard,
            fileKind: fileKind, restoresSelectionOnRedo: isMathCommand(command)
        )
    }

    static func applyReplacement(
        _ replacementString: String, replacementRange: NSRange, newSelection: NSRange,
        to textView: STTextView, editingGuard: EditingBehaviorGuard
    ) {
        let edit = MarkdownEditResult(
            replacementRange: replacementRange, replacementString: replacementString, newSelection: newSelection
        )
        applyEdit(edit, to: textView, editingGuard: editingGuard, restoresSelectionOnRedo: false)
    }

    static func isMathCommand(_ command: MarkdownEditCommand) -> Bool {
        if case .format(.insertInlineMath) = command { return true }
        if case .format(.insertDisplayMath) = command { return true }
        return false
    }

    private static func propose(
        _ command: MarkdownEditCommand, selection: NSRange, in textView: STTextView,
        editingGuard: EditingBehaviorGuard, fileKind: FileKind, restoresSelectionOnRedo: Bool = false
    ) -> EditingBehaviorProposal? {
        guard !editingGuard.isApplying, MarkdownEditing.shouldHandleBehavior(hasMarkedText: textView.hasMarkedText())
        else { return nil }
        let afterFence = (textView as? MarkdownSTTextView)?.typedFenceOpener.ends(at: selection) ?? false
        let edit = if let storage = MarkdownTextView.textStorage(of: textView) {
            MarkdownEditing.apply(
                command, in: storage, selection: selection, fileKind: fileKind, afterTypingFence: afterFence
            ) { (textView.textDelegate as? MarkdownTextViewCoordinator)?.nativeSourceCache.copy(from: storage) }
        } else {
            MarkdownEditing.apply(
                command, to: textView.text ?? "", selection: selection, fileKind: fileKind, afterTypingFence: afterFence
            )
        }
        guard let edit else { return nil }
        return edit.replacementRange.length == 0 && edit.replacementString.isEmpty
            ? .selectionOnly(edit) : .textMutation(edit, restoresSelectionOnRedo: restoresSelectionOnRedo)
    }

    private static func applyEdit(
        _ edit: MarkdownEditResult, to textView: STTextView,
        editingGuard: EditingBehaviorGuard, restoresSelectionOnRedo: Bool
    ) {
        if edit.replacementRange.length == 0, edit.replacementString.isEmpty {
            textView.textSelection = edit.newSelection
            return
        }
        editingGuard.isApplying = true
        defer { editingGuard.isApplying = false }
        if restoresSelectionOnRedo {
            insertMath(edit, in: textView)
            return
        }
        textView.insertText(edit.replacementString, replacementRange: edit.replacementRange)
        textView.textSelection = edit.newSelection
    }

    /// STTextView's undo closure reselects the whole replacement on redo. Group a second action
    /// that puts the caret back on the inner selection (`$[[formula]]$`, not `$formula$`).
    private static func insertMath(_ edit: MarkdownEditResult, in textView: STTextView) {
        let mgr = textView.undoManager.flatMap { $0.isUndoRegistrationEnabled ? $0 : nil }
        let length = { MarkdownTextView.textStorage(of: textView)?.length ?? 0 }
        let previousSelection = textView.selectedRange(), previousLength = length()
        var applied = false
        // App has accepted or refused the edit when this arrives, and STTextView registers it
        // afterwards. A refusal has restored the source, so it must not open a group.
        let observer = NotificationCenter.default.addObserver(
            forName: STTextView.textDidChangeNotification, object: textView, queue: nil
        ) { _ in
            MainActor.assumeIsolated {
                guard !applied, holdsReplacement(edit, previousLength: previousLength, in: textView) else { return }
                applied = true
                // End typing before opening our group, or STTextView will close ours instead.
                textView.breakUndoCoalescing()
                mgr?.beginUndoGrouping()
            }
        }
        textView.insertText(edit.replacementString, replacementRange: edit.replacementRange)
        NotificationCenter.default.removeObserver(observer)
        guard applied else {
            textView.textSelection = previousSelection.clamped(toLength: length())
            return
        }
        // Key dispatch can start another typing group inside the command.
        textView.breakUndoCoalescing()
        registerMathCommandSelectionRedo(edit.newSelection, on: textView)
        mgr?.endUndoGrouping()
        textView.textSelection = edit.newSelection
    }

    /// Compares the length and the edited range, so the check does not grow with the document.
    private static func holdsReplacement(
        _ edit: MarkdownEditResult, previousLength: Int, in textView: STTextView
    ) -> Bool {
        let range = NSRange(edit.replacementRange.location, (edit.replacementString as NSString).length)
        guard let storage = MarkdownTextView.textStorage(of: textView),
              storage.length == previousLength - edit.replacementRange.length + range.length else { return false }
        return MarkdownTextViewCoordinator.storage(storage, holds: edit.replacementString, at: range)
    }

    /// Redo of a math insertion selects the whole inserted string. Re-register
    /// on both undo and redo so a later redo still restores `selection` after
    /// the text action, which runs first.
    private static func registerMathCommandSelectionRedo(_ selection: NSRange, on textView: STTextView) {
        guard let mgr = textView.undoManager, mgr.isUndoRegistrationEnabled else { return }
        mgr.registerUndo(withTarget: textView) { view in
            MainActor.assumeIsolated {
                registerMathCommandSelectionRedo(selection, on: view)
                if view.undoManager?.isRedoing == true {
                    let len = MarkdownTextView.textStorage(of: view)?.length ?? 0
                    view.textSelection = selection.clamped(toLength: len)
                }
            }
        }
    }
}
