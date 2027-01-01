import Foundation

private typealias Edit = MarkdownTextEditingSupport

public struct MarkdownEditResult: Equatable, Sendable {
    public let replacementRange: NSRange, replacementString: String, newSelection: NSRange

    public init(replacementRange: NSRange, replacementString: String, newSelection: NSRange) {
        self.replacementRange = replacementRange
        self.replacementString = replacementString
        self.newSelection = newSelection
    }

    init(_ loc: Int, _ len: Int, _ str: String, sel: Int, _ selLen: Int = 0) {
        self.init(replacementRange: NSRange(loc, len), replacementString: str, newSelection: NSRange(sel, selLen))
    }

    init(_ range: NSRange, _ str: String, sel: NSRange) {
        self.init(replacementRange: range, replacementString: str, newSelection: sel)
    }
}

public enum MarkdownFormattingCommand: Equatable, Hashable, Sendable {
    case bold, italic, strikethrough, inlineCode, link, paragraph, quote, codeFence
    case heading(level: Int), insertInlineMath, insertDisplayMath
}

public enum MarkdownEditCommand: Equatable, Sendable {
    case insertNewline(fileKind: FileKind), insertTab(backwards: Bool), type(String, fileKind: FileKind)
    case toggleCheckbox, formatTable, format(MarkdownFormattingCommand)

    public init?(typedText: String, fileKind: FileKind) {
        switch typedText {
        case "\n", "\r", "\u{2028}", "\u{2029}": self = .insertNewline(fileKind: fileKind)
        case "\t": self = .insertTab(backwards: false)
        case "\u{19}": self = .insertTab(backwards: true)
        case "*", "_", "`", "(", "[", "{", "\"", ")", "]", "}": self = .type(typedText, fileKind: fileKind)
        case "<" where fileKind == .mdx, ">" where fileKind == .mdx: self = .type(typedText, fileKind: fileKind)
        default: return nil
        }
    }
}

public enum MarkdownEditing {
    public static func shouldHandleBehavior(hasMarkedText: Bool) -> Bool {
        !hasMarkedText
    }

    /// `afterTypingFence`: the caret ends a fence opener typed in this session, so Enter closes it
    /// even where the lines below already read as balanced code blocks.
    public static func apply(
        _ command: MarkdownEditCommand, to text: String, selection: NSRange, fileKind: FileKind = .markdown,
        afterTypingFence: Bool = false
    ) -> MarkdownEditResult? {
        dispatch(
            command, EditingSource { text }, selection: selection, fileKind: fileKind,
            afterTypingFence: afterTypingFence
        )
    }

    /// `source`: the storage's exact text, when the caller already holds it as a native string. Without
    /// it, any command that reads more than a few characters copies the whole document first.
    public static func apply(
        _ command: MarkdownEditCommand, in storage: NSMutableAttributedString, selection: NSRange,
        fileKind: FileKind = .markdown, afterTypingFence: Bool = false, source: @escaping () -> String? = { nil }
    ) -> MarkdownEditResult? {
        dispatch(
            command, EditingSource(storage) { source() ?? storage.string }, selection: selection, fileKind: fileKind,
            afterTypingFence: afterTypingFence
        )
    }

    private static func dispatch(
        _ cmd: MarkdownEditCommand, _ source: EditingSource, selection: NSRange, fileKind: FileKind,
        afterTypingFence: Bool
    ) -> MarkdownEditResult? {
        // Tab between table cells replaces no text, so a selection that splits a scalar may still move.
        if case let .insertTab(back) = cmd, selection.fits(inUTF16Length: source.utf16.length),
           let navigation = TableEditing.handleTab(in: source.string, selection: selection, backwards: back)
        { return navigation }
        guard let selection = source.validated(selection, for: cmd) else { return nil }
        switch cmd {
        case let .insertNewline(fk):
            let src = source.string
            return TableEditing.handleEnter(in: src, selection: selection)
                ?? CodeFenceEditing.handleEnter(in: src, selection: selection, afterTypingFence: afterTypingFence)
                ?? ListEditing.handleEnter(in: src, selection: selection, fileKind: fk)
        case let .insertTab(back): return ListEditing.handleTab(
                in: source.string,
                selection: selection,
                backwards: back
            )
        case let .type(input, fk):
            return handleAutoPair(input, in: source.utf16, selection: selection, fileKind: fk)
        case .toggleCheckbox: return CheckboxEditing.toggle(in: source.string, selection: selection)
        case .formatTable: return TableEditing.format(in: source.string, selection: selection)
        case let .format(fmt):
            return FormattingEditing.apply(fmt, to: source.string, selection: selection, fileKind: fileKind)
        }
    }

    private static let pairs = ["*": "*", "_": "_", "`": "`", "(": ")", "[": "]", "{": "}", "\"": "\""]
    private static let closers: Set<String> = ["_", "`", ")", "]", "}", "\""]

    private static func handleAutoPair(
        _ input: String, in storage: @autoclosure () -> NSString, selection: NSRange, fileKind: FileKind
    ) -> MarkdownEditResult? {
        guard (input as NSString).length == 1, input != "*" || selection.length > 0 else { return nil }
        if selection.length == 0, closers.contains(input) || (input == ">" && fileKind == .mdx) {
            let src = storage()
            if selection.location < src.length, src.character(at: selection.location) == input.utf16.first {
                return MarkdownEditResult(selection, "", sel: NSRange(selection.location + 1, 0))
            }
        }
        guard let close = pairs[input] ?? (input == "<" && fileKind == .mdx ? ">" : nil) else { return nil }
        if input == "`", selection.length == 0, selection.location >= 2 {
            let src = storage()
            if src.character(at: selection.location - 1) == 0x60, src.character(at: selection.location - 2) == 0x60 {
                return nil
            }
        }
        if followsWordCharacter(input, in: storage(), selection: selection) { return nil }
        let sel = selection.length > 0 ? storage().substring(with: selection) : ""
        return MarkdownEditResult(
            selection,
            input + sel + close,
            sel: NSRange(selection.location + 1, selection.length)
        )
    }

    /// `_` straight after a letter, digit or mark is inside a word (`snake_case`), where CommonMark
    /// never lets it open emphasis, and a `"` there is an inch mark or a closing quote.
    private static func followsWordCharacter(
        _ input: String, in storage: @autoclosure () -> NSString, selection: NSRange
    ) -> Bool {
        guard input == "_" || input == "\"", selection.length == 0, selection.location > 0 else { return false }
        let src = storage()
        let previous = src.substring(with: src.rangeOfComposedCharacterSequence(at: selection.location - 1))
        switch previous.unicodeScalars.last?.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter, .decimalNumber,
             .letterNumber, .otherNumber, .nonspacingMark, .spacingMark, .enclosingMark: return true
        case .connectorPunctuation: return input == "_"
        default: return false
        }
    }
}

private final class EditingSource {
    private let storage: NSMutableAttributedString?, makeString: () -> String
    private(set) lazy var string = makeString()

    init(_ storage: NSMutableAttributedString? = nil, string: @escaping () -> String) {
        self.storage = storage
        makeString = string
    }

    var utf16: NSString {
        storage?.mutableString ?? string as NSString
    }

    /// Only the math commands accept an out-of-bounds selection, clamped to the text. No command
    /// accepts one that splits a surrogate pair.
    func validated(_ requested: NSRange, for command: MarkdownEditCommand) -> NSRange? {
        if contains(requested) { return requested }
        guard command == .format(.insertInlineMath) || command == .format(.insertDisplayMath) else { return nil }
        let clamped = Edit.clamped(requested, to: string)
        return clamped != requested && contains(clamped) ? clamped : nil
    }

    private func contains(_ selection: NSRange) -> Bool {
        if selection.location == 0, selection.length == 0 { return true }
        let units = utf16
        guard selection.fits(inUTF16Length: units.length) else { return false }
        return units.isScalarBoundary(at: selection.location)
            && (selection.length == 0 || units.isScalarBoundary(at: NSMaxRange(selection)))
    }
}

struct MarkdownLine {
    let range: NSRange, fullRange: NSRange, text: String, endLocation: Int, fullEndLocation: Int
    var terminatorRange: NSRange {
        NSRange(endLocation, fullEndLocation - endLocation)
    }
}

enum MarkdownTextEditingSupport {
    static func line(containing location: Int, in text: String) -> MarkdownLine {
        line(
            containing: location,
            in: text as NSString
        )
    }

    static func line(containing location: Int, in storage: NSString) -> MarkdownLine {
        let len = storage.length
        var probe = min(max(location, 0), len)
        // Step back over `\r` when landing on the `\n` half of a CRLF pair (BUG-11).
        if probe > 0, probe < len, storage.character(at: probe) == 10,
           storage.character(at: probe - 1) == 13 { probe -= 1 }
        let start = lineStart(before: probe, in: storage)
        var lineEnd = probe
        while lineEnd < len, storage.character(at: lineEnd) != 10, storage.character(at: lineEnd) != 13 {
            lineEnd += 1
        }
        let isCRLF = lineEnd + 1 < len && storage.character(at: lineEnd) == 13 && storage
            .character(at: lineEnd + 1) == 10
        let fullEnd = lineEnd < len ? lineEnd + (isCRLF ? 2 : 1) : lineEnd
        let range = NSRange(start, lineEnd - start)
        return MarkdownLine(
            range: range, fullRange: NSRange(start, fullEnd - start),
            text: storage.substring(with: range), endLocation: lineEnd, fullEndLocation: fullEnd
        )
    }

    static func lineStart(before location: Int, in storage: NSString) -> Int {
        var start = location
        while start > 0, storage.character(at: start - 1) != 10, storage.character(at: start - 1) != 13 {
            start -= 1
        }
        return start
    }

    static func lines(overlapping selection: NSRange, in storage: NSString) -> [MarkdownLine] {
        let len = storage.length, start = min(max(selection.location, 0), len)
        let end = start + min(max(selection.length, 0), len - start)
        var result: [MarkdownLine] = [], cur = start
        repeat {
            let next = line(containing: cur, in: storage)
            result.append(next)
            guard next.fullEndLocation > cur else { break }
            cur = next.fullEndLocation
        } while cur < end
        return result
    }

    /// The terminator a helper inserts to start a new line on `line`: the line's own
    /// terminator, else (the last line has none) the previous line's, else `\n`. Using the
    /// surrounding terminator keeps CRLF and CR documents from gaining mixed line endings.
    static func insertedLineTerminator(on line: MarkdownLine, in text: String) -> String {
        let storage = text as NSString
        if line.terminatorRange.length > 0 { return storage.substring(with: line.terminatorRange) }
        let start = line.range.location
        guard start > 0 else { return "\n" }
        switch storage.character(at: start - 1) {
        case 10: return start > 1 && storage.character(at: start - 2) == 13 ? "\r\n" : "\n"
        case 13: return "\r"
        default: return "\n"
        }
    }

    static func replacementRange(covering lines: [MarkdownLine]) -> NSRange? {
        guard let first = lines.first, let last = lines.last else { return nil }
        return NSRange(first.range.location, last.endLocation - first.range.location)
    }

    static func joinedLineText(_ lines: [MarkdownLine], in text: String,
                               _ transform: (MarkdownLine) -> String) -> String
    {
        let storage = text as NSString
        return lines.enumerated().map { idx, line in
            transform(line) + (idx < lines.count - 1 ? storage.substring(with: line.terminatorRange) : "")
        }.joined()
    }

    static func hasString(_ candidate: String, at loc: Int, in storage: NSString) -> Bool {
        let len = (candidate as NSString).length
        return loc >= 0 && loc + len <= storage.length
            && storage.compare(candidate, options: .literal, range: NSRange(loc, len)) == .orderedSame
    }

    static func clamped(_ range: NSRange, to text: String) -> NSRange {
        let len = (text as NSString).length, loc = min(max(range.location, 0), len)
        return NSRange(loc, min(max(range.length, 0), len - loc))
    }

    static func leadingWhitespaceLength(in line: String) -> Int {
        line.utf16.prefix { $0 == 32 || $0 == 9 }.count
    }

    static func isBlank(_ string: String) -> Bool {
        string.trimmingCharacters(in: .whitespaces).isEmpty
    }
}
