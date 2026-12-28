import AppKit
import MarkdownCore
import STTextView

final class EditingBehaviorGuard { var isApplying = false }

enum EditingBehaviorProposal {
    case allowNativeInput, selectionOnly(MarkdownEditResult)
    case textMutation(MarkdownEditResult, restoresSelectionOnRedo: Bool = false)
}

@MainActor
public final class EditorCommandProxy: ObservableObject {
    fileprivate static let routes = NSMapTable<STTextView, RouteBox>.weakToStrongObjects()
    private weak var textView: STTextView?
    private(set) var fileKind: FileKind = .markdown
    private var performCommand: ((MarkdownEditCommand) -> Void)?
    public init() {}
    public func perform(_ command: MarkdownEditCommand) {
        if textView != nil { performCommand?(command) }
    }

    public func update(fileKind: FileKind) {
        self.fileKind = fileKind
    }

    func attach(to textView: STTextView, fileKind: FileKind, performCommand: @escaping (MarkdownEditCommand) -> Void) {
        self.textView = textView; self.fileKind = fileKind; self.performCommand = performCommand
        Self.routes.setObject(RouteBox(performCommand), forKey: textView)
    }

    func detach(from textView: STTextView) {
        guard self.textView === textView else { return }
        self.textView = nil; performCommand = nil; Self.routes.removeObject(forKey: textView)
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
        case let .selectionOnly(edit): textView.textSelection = edit.newSelection; return false
        case let .textMutation(edit, redoSel):
            applyEdit(edit, to: textView, editingGuard: editingGuard, restoresSelectionOnRedo: redoSel); return false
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
        let edit = MarkdownTextView.textStorage(of: textView).map {
            MarkdownEditing.apply(command, in: $0, selection: selection, fileKind: fileKind)
        } ?? MarkdownEditing.apply(command, to: textView.text ?? "", selection: selection, fileKind: fileKind)
        guard let edit else { return nil }
        return edit.replacementRange.length == 0 && edit.replacementString.isEmpty
            ? .selectionOnly(edit) : .textMutation(edit, restoresSelectionOnRedo: restoresSelectionOnRedo)
    }

    private static func applyEdit(
        _ edit: MarkdownEditResult, to textView: STTextView,
        editingGuard: EditingBehaviorGuard, restoresSelectionOnRedo: Bool
    ) {
        if edit.replacementRange.length == 0, edit.replacementString.isEmpty {
            textView.textSelection = edit.newSelection; return
        }
        editingGuard.isApplying = true; defer { editingGuard.isApplying = false }
        let mgr = textView.undoManager, groupRedo = restoresSelectionOnRedo && mgr?.isUndoRegistrationEnabled == true
        let current = { MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? "" }
        let before = groupRedo ? current() : nil
        if groupRedo { mgr?.beginUndoGrouping() }
        textView.insertText(edit.replacementString, replacementRange: edit.replacementRange)
        if groupRedo {
            if current() != before { registerMathCommandSelectionRedo(edit.newSelection, on: textView) }
            mgr?.endUndoGrouping()
        }
        textView.textSelection = edit.newSelection
    }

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

// MARK: - Inline Completions

@MainActor
final class MarkdownCompletionItem: @preconcurrency STCompletionItem {
    private static let kindTitles: [Completion.Kind: String] = [
        .snippet: "Snippet", .language: "Language", .filePath: "File", .imagePath: "Image",
        .headingAnchor: "Heading", .emoji: "Emoji", .frontmatterKey: "Frontmatter", .component: "Component",
    ]
    let id: String, completion: Completion
    init(completion: Completion) {
        id = completion.id; self.completion = completion
    }

    var view: NSView {
        let row = NSStackView(); row.orientation = .horizontal; row.alignment = .centerY; row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        let label = NSTextField(labelWithString: completion.label)
        label.font = .systemFont(ofSize: 12, weight: .medium); label.lineBreakMode = .byTruncatingMiddle
        let detail = NSTextField(labelWithString: Self.kindTitles[completion.kind] ?? "")
        detail.font = .systemFont(ofSize: 11); detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        row.addArrangedSubview(label); row.addArrangedSubview(detail)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        detail.setContentHuggingPriority(.required, for: .horizontal)
        row.frame = NSRect(x: 0, y: 0, width: 280, height: 24); return row
    }
}

@MainActor
enum EditorCompletionSupport {
    static let recentCompletionLimit = 20

    static func shouldTriggerCompletion(
        replacementString: String, emojiShortcodePrefixBeforeChange: @autoclosure () -> String?, fileKind: FileKind
    ) -> Bool {
        guard replacementString.utf16.count == 1 else { return false }
        switch replacementString {
        case "#", ">", "-", "`", "(", "/": return true
        case "<": return fileKind == .mdx
        default:
            guard let unit = replacementString.utf16.first, isShortcodeBodyChar(unit),
                  let query = emojiShortcodePrefixBeforeChange() else { return false }
            return !query.isEmpty
        }
    }

    static func emojiShortcodePrefixBeforeSelection(
        in textView: STTextView, selection proposedSelection: NSRange? = nil, limit: Int = 64
    ) -> String? {
        guard let storage = MarkdownTextView.textStorage(of: textView)?.mutableString else { return nil }
        let raw = proposedSelection ?? textView.selectedRange()
        guard raw.location != NSNotFound else { return nil }
        let cursor = min(max(raw.location, 0), storage.length)
        var loc = cursor, rem = limit
        while loc > 0, rem > 0 {
            let prev = loc - 1, unit = storage.character(at: prev)
            if unit == 58 { // ':'
                let before = prev == 0 ? 32 : storage.character(at: prev - 1)
                guard before == 32 || before == 9 || before == 10 || before == 13 else { return nil }
                return storage.substring(with: NSRange(prev + 1, cursor - prev - 1))
            }
            guard isShortcodeBodyChar(unit) else { return nil }
            loc = prev; rem -= 1
        }
        return nil
    }

    static func insert(_ completion: Completion, into textView: STTextView, editingGuard: EditingBehaviorGuard) {
        guard !editingGuard.isApplying else { return }
        let len = MarkdownTextView.textStorage(of: textView)?.length ?? 0
        let rep = completion.replacementRange.clamped(toLength: len)
        editingGuard.isApplying = true; textView.insertText(completion.insertText, replacementRange: rep)
        editingGuard.isApplying = false
        let newLen = MarkdownTextView.textStorage(of: textView)?.length ?? 0
        textView.textSelection = NSRange(min(rep.location + (completion.insertText as NSString).length, newLen), 0)
    }

    static func recentCompletionIDs(
        selecting completionID: String, existing: [String], limit: Int = recentCompletionLimit
    ) -> [String] {
        Array(([completionID] + existing.filter { $0 != completionID }).prefix(limit))
    }

    private static func isShortcodeBodyChar(_ unit: unichar) -> Bool {
        (48 ... 57).contains(unit) || (65 ... 90).contains(unit) || (97 ... 122).contains(unit)
            || unit == 95 || unit == 43 || unit == 45
    }
}
