import Foundation

public struct MarkdownEditResult: Equatable, Sendable {
    public let replacementRange: NSRange
    public let replacementString: String
    public let newSelection: NSRange

    public init(replacementRange: NSRange, replacementString: String, newSelection: NSRange) {
        self.replacementRange = replacementRange
        self.replacementString = replacementString
        self.newSelection = newSelection
    }
}

public enum MarkdownFormattingCommand: Equatable, Sendable {
    case bold
    case italic
    case strikethrough
    case inlineCode
    case link
    case heading(level: Int)
    case paragraph
    case quote
    case codeFence
    case insertInlineMath
    case insertDisplayMath
}

public enum MarkdownEditCommand: Equatable, Sendable {
    case insertNewline(fileKind: FileKind)
    case insertTab(backwards: Bool)
    case type(String, fileKind: FileKind)
    case toggleCheckbox
    case formatTable
    case format(MarkdownFormattingCommand)

    public init?(typedText: String, fileKind: FileKind) {
        switch typedText {
        case "\n", "\r", "\u{2028}", "\u{2029}": self = .insertNewline(fileKind: fileKind)
        case "\t": self = .insertTab(backwards: false)
        case "\u{19}": self = .insertTab(backwards: true)
        case "*", "_", "`", "(", "[", "{", "\"", ")", "]", "}": self = .type(typedText, fileKind: fileKind)
        case "<", ">":
            guard fileKind == .mdx else { return nil }
            self = .type(typedText, fileKind: fileKind)
        default: return nil
        }
    }
}

public enum MarkdownEditing {
    public static func shouldHandleBehavior(hasMarkedText: Bool) -> Bool {
        !hasMarkedText
    }

    public static func apply(
        _ command: MarkdownEditCommand,
        to text: String,
        selection: NSRange,
        fileKind: FileKind = .markdown,
        afterTypingFence: Bool = false
    ) -> MarkdownEditResult? {
        apply(
            command,
            source: .text(text),
            selection: selection,
            fileKind: fileKind,
            afterTypingFence: afterTypingFence
        )
    }

    public static func apply(
        _ command: MarkdownEditCommand,
        in storage: NSMutableAttributedString,
        selection: NSRange,
        fileKind: FileKind = .markdown,
        afterTypingFence: Bool = false
    ) -> MarkdownEditResult? {
        apply(
            command,
            source: .storage(storage),
            selection: selection,
            fileKind: fileKind,
            afterTypingFence: afterTypingFence
        )
    }

    /// `afterTypingFence`: the caret ends a fence opener typed in this session, so Enter
    /// closes it even where the lines below already read as balanced code blocks.
    private static func apply(
        _ command: MarkdownEditCommand,
        source: EditingSource,
        selection: NSRange,
        fileKind: FileKind,
        afterTypingFence: Bool
    ) -> MarkdownEditResult? {
        if !source.contains(selection) {
            guard command == .format(.insertInlineMath) || command == .format(.insertDisplayMath) else { return nil }
        }
        switch command {
        case let .insertNewline(fileKind):
            let text = source.string
            return TableEditing.handleEnter(in: text, selection: selection)
                ?? CodeFenceEditing.handleEnter(in: text, selection: selection, afterTypingFence: afterTypingFence)
                ?? ListEditing.handleEnter(in: text, selection: selection, fileKind: fileKind)
        case let .insertTab(backwards):
            let text = source.string
            return TableEditing.handleTab(in: text, selection: selection, backwards: backwards)
                ?? ListEditing.handleTab(in: text, selection: selection, backwards: backwards)
        case let .type(input, fileKind):
            return AutoPairing.handleTyping(input, in: source.utf16, selection: selection, fileKind: fileKind)
        case .toggleCheckbox:
            return CheckboxEditing.toggle(in: source.string, selection: selection)
        case .formatTable:
            return TableEditing.format(in: source.string, selection: selection)
        case let .format(command):
            return FormattingEditing.apply(command, to: source.string, selection: selection, fileKind: fileKind)
        }
    }
}

private enum EditingSource {
    case text(String)
    case storage(NSMutableAttributedString)

    var string: String {
        switch self {
        case let .text(text): text
        case let .storage(storage): storage.string
        }
    }

    var utf16: NSString {
        switch self {
        case let .text(text): text as NSString
        case let .storage(storage): storage.mutableString
        }
    }

    func contains(_ selection: NSRange) -> Bool {
        switch self {
        case let .storage(storage):
            return selection.fits(inUTF16Length: storage.length)
        case let .text(text):
            let withinMinimumLength = text.utf8.withContiguousStorageIfAvailable {
                selection.fits(inUTF16Length: $0.count / 3)
            } == true
            return withinMinimumLength || selection.fits(inUTF16Length: text.utf16.count)
        }
    }
}
