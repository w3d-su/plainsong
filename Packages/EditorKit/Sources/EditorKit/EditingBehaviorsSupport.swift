import AppKit
import MarkdownCore
import STTextView

final class EditingBehaviorGuard {
    var isApplying = false
}

enum EditingBehaviorProposal {
    case allowNativeInput
    case selectionOnly(MarkdownEditResult)
    case textMutation(MarkdownEditResult, restoresSelectionOnRedo: Bool = false)
}

@MainActor
public final class EditorCommandProxy: ObservableObject {
    private weak var textView: STTextView?
    private var fileKind: FileKind = .markdown
    private var performCommand: ((MarkdownEditCommand) -> Void)?

    public init() {}

    public func perform(_ command: MarkdownEditCommand) {
        guard textView != nil else { return }
        performCommand?(command)
    }

    public func update(fileKind: FileKind) {
        self.fileKind = fileKind
    }

    func attach(
        to textView: STTextView, fileKind: FileKind,
        performCommand: @escaping (MarkdownEditCommand) -> Void
    ) {
        self.textView = textView
        self.fileKind = fileKind
        self.performCommand = performCommand
        EditorCommandResponderRegistry.attach(to: textView, performCommand: performCommand)
    }

    func detach(from textView: STTextView) {
        guard self.textView === textView else { return }
        self.textView = nil
        performCommand = nil
        EditorCommandResponderRegistry.detach(from: textView)
    }

    func currentFileKind() -> FileKind {
        fileKind
    }
}

final class MarkdownEditCommandBox: NSObject {
    let command: MarkdownEditCommand
    init(_ command: MarkdownEditCommand) {
        self.command = command
    }
}

@MainActor
public enum EditorCommandDispatcher {
    public static func perform(_ command: MarkdownEditCommand) {
        NSApp.sendAction(
            #selector(STTextView.plainsongPerformEditCommand(_:)),
            to: nil,
            from: MarkdownEditCommandBox(command)
        )
    }
}

@MainActor
private enum EditorCommandResponderRegistry {
    private final class Route: NSObject {
        let performCommand: (MarkdownEditCommand) -> Void
        init(performCommand: @escaping (MarkdownEditCommand) -> Void) {
            self.performCommand = performCommand
        }
    }

    /// Weak-keyed table so detached or deallocated text views never leak routes or hit pointer reuse.
    private static let routes = NSMapTable<STTextView, Route>.weakToStrongObjects()

    static func attach(to textView: STTextView, performCommand: @escaping (MarkdownEditCommand) -> Void) {
        routes.setObject(Route(performCommand: performCommand), forKey: textView)
    }

    static func detach(from textView: STTextView) {
        routes.removeObject(forKey: textView)
    }

    static func perform(_ command: MarkdownEditCommand, in textView: STTextView) {
        routes.object(forKey: textView)?.performCommand(command)
    }
}

@MainActor
extension STTextView {
    @objc func plainsongPerformEditCommand(_ sender: Any?) {
        guard let box = sender as? MarkdownEditCommandBox else { return }
        if let window, !window.isKeyWindow, NSApp?.keyWindow != nil { return }
        EditorCommandResponderRegistry.perform(box.command, in: self)
    }
}

@MainActor
enum EditingBehaviorsSupport {
    static func handleProposedChange(
        in textView: STTextView, affectedRange: NSTextRange,
        replacementString: String?, fileKind: FileKind, editingGuard: EditingBehaviorGuard
    ) -> Bool {
        apply(
            proposedChange(
                in: textView, affectedRange: affectedRange,
                replacementString: replacementString, fileKind: fileKind, editingGuard: editingGuard
            ),
            to: textView,
            editingGuard: editingGuard
        )
    }

    static func proposedChange(
        in textView: STTextView, affectedRange: NSTextRange,
        replacementString: String?, fileKind: FileKind, editingGuard: EditingBehaviorGuard
    ) -> EditingBehaviorProposal {
        guard !editingGuard.isApplying,
              MarkdownEditing.shouldHandleBehavior(hasMarkedText: textView.hasMarkedText()),
              let replacementString,
              let command = MarkdownEditCommand(typedText: replacementString, fileKind: fileKind)
        else { return .allowNativeInput }
        let selection = NSRange(affectedRange, in: textView.textContentManager)
        guard selection.location != NSNotFound,
              let edit = edit(for: command, textView: textView, selection: selection, fileKind: fileKind)
        else { return .allowNativeInput }
        return proposal(for: edit)
    }

    static func apply(
        _ proposal: EditingBehaviorProposal, to textView: STTextView, editingGuard: EditingBehaviorGuard
    ) -> Bool {
        switch proposal {
        case .allowNativeInput:
            return true
        case let .selectionOnly(edit):
            textView.textSelection = edit.newSelection
            return false
        case let .textMutation(edit, restoresSelectionOnRedo):
            applyEdit(edit, to: textView, editingGuard: editingGuard, restoresSelectionOnRedo: restoresSelectionOnRedo)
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
        guard !editingGuard.isApplying,
              MarkdownEditing.shouldHandleBehavior(hasMarkedText: textView.hasMarkedText()),
              let edit = edit(for: command, textView: textView, selection: textView.selectedRange(), fileKind: fileKind)
        else { return nil }
        return proposal(for: edit, restoresSelectionOnRedo: isMathCommand(command))
    }

    static func applyReplacement(
        _ replacementString: String, replacementRange: NSRange, newSelection: NSRange,
        to textView: STTextView, editingGuard: EditingBehaviorGuard
    ) {
        applyEdit(
            MarkdownEditResult(
                replacementRange: replacementRange, replacementString: replacementString, newSelection: newSelection
            ),
            to: textView, editingGuard: editingGuard, restoresSelectionOnRedo: false
        )
    }

    static func isMathCommand(_ command: MarkdownEditCommand) -> Bool {
        switch command {
        case .format(.insertInlineMath), .format(.insertDisplayMath): true
        default: false
        }
    }

    private static func edit(
        for command: MarkdownEditCommand, textView: STTextView, selection: NSRange, fileKind: FileKind
    ) -> MarkdownEditResult? {
        if let storage = MarkdownTextView.textStorage(of: textView) {
            return MarkdownEditing.apply(command, in: storage, selection: selection, fileKind: fileKind)
        }
        return MarkdownEditing.apply(command, to: textView.text ?? "", selection: selection, fileKind: fileKind)
    }

    private static func proposal(
        for edit: MarkdownEditResult, restoresSelectionOnRedo: Bool = false
    ) -> EditingBehaviorProposal {
        if edit.replacementRange.length == 0, edit.replacementString.isEmpty {
            return .selectionOnly(edit)
        }
        return .textMutation(edit, restoresSelectionOnRedo: restoresSelectionOnRedo)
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
        let undoManager = textView.undoManager
        let groupsSelectionRedo = restoresSelectionOnRedo && undoManager?.isUndoRegistrationEnabled == true
        let textBefore = groupsSelectionRedo
            ? (MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? "") : nil
        if groupsSelectionRedo { undoManager?.beginUndoGrouping() }
        textView.insertText(edit.replacementString, replacementRange: edit.replacementRange)
        if groupsSelectionRedo {
            let textAfter = MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? ""
            if textAfter != textBefore { registerMathCommandSelectionRedo(edit.newSelection, on: textView) }
            undoManager?.endUndoGrouping()
        }
        textView.textSelection = edit.newSelection
    }

    private static func registerMathCommandSelectionRedo(_ selection: NSRange, on textView: STTextView) {
        guard let undoManager = textView.undoManager, undoManager.isUndoRegistrationEnabled else { return }
        undoManager.registerUndo(withTarget: textView) { textView in
            MainActor.assumeIsolated {
                registerMathCommandSelectionRedo(selection, on: textView)
                guard textView.undoManager?.isRedoing == true else { return }
                let length = MarkdownTextView.textStorage(of: textView)?.length ?? 0
                textView.textSelection = selection.clamped(toLength: length)
            }
        }
    }
}
