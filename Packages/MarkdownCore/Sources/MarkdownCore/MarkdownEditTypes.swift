import Foundation

private typealias Edit = MarkdownTextEditingSupport

public struct MarkdownEditResult: Equatable, Sendable {
    public let replacementRange: NSRange, replacementString: String, newSelection: NSRange

    public init(replacementRange: NSRange, replacementString: String, newSelection: NSRange) {
        self.replacementRange = replacementRange; self.replacementString = replacementString; self
            .newSelection = newSelection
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

    public static func apply(
        _ command: MarkdownEditCommand, to text: String, selection: NSRange, fileKind: FileKind = .markdown
    ) -> MarkdownEditResult? {
        let valid = text.utf8.withContiguousStorageIfAvailable { selection.fits(inUTF16Length: $0.count / 3) } == true
            || selection.fits(inUTF16Length: text.utf16.count)
        guard valid || allowsOutOfBoundsSelection(command) else { return nil }
        return dispatch(command, text: { text }, utf16: { text as NSString }, selection: selection, fileKind: fileKind)
    }

    public static func apply(
        _ command: MarkdownEditCommand, in storage: NSMutableAttributedString, selection: NSRange,
        fileKind: FileKind = .markdown
    ) -> MarkdownEditResult? {
        guard selection.fits(inUTF16Length: storage.length) || allowsOutOfBoundsSelection(command) else { return nil }
        return dispatch(
            command, text: { storage.string }, utf16: { storage.mutableString },
            selection: selection, fileKind: fileKind
        )
    }

    private static func allowsOutOfBoundsSelection(_ cmd: MarkdownEditCommand) -> Bool {
        cmd == .format(.insertInlineMath) || cmd == .format(.insertDisplayMath)
    }

    private static func dispatch(
        _ cmd: MarkdownEditCommand, text: () -> String, utf16: () -> NSString,
        selection: NSRange, fileKind: FileKind
    ) -> MarkdownEditResult? {
        switch cmd {
        case let .insertNewline(fk):
            let src = text()
            return TableEditing.handleEnter(in: src, selection: selection)
                ?? handleFenceEnter(in: src, selection: selection)
                ?? ListEditing.handleEnter(in: src, selection: selection, fileKind: fk)
        case let .insertTab(back):
            let src = text()
            return TableEditing.handleTab(in: src, selection: selection, backwards: back)
                ?? ListEditing.handleTab(in: src, selection: selection, backwards: back)
        case let .type(input, fk): return handleAutoPair(input, in: utf16(), selection: selection, fileKind: fk)
        case .toggleCheckbox: return CheckboxEditing.toggle(in: text(), selection: selection)
        case .formatTable: return TableEditing.format(in: text(), selection: selection)
        case let .format(fmt): return FormattingEditing.apply(fmt, to: text(), selection: selection, fileKind: fileKind)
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
        let sel = selection.length > 0 ? storage().substring(with: selection) : ""
        return MarkdownEditResult(
            selection,
            input + sel + close,
            sel: NSRange(selection.location + 1, selection.length)
        )
    }

    private static func handleFenceEnter(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard selection.length == 0 else { return nil }
        let storage = text as NSString, line = Edit.line(containing: selection.location, in: storage)
        let before = storage.slice(line.range.location, selection.location - line.range.location)
        let after = storage.slice(selection.location, line.endLocation - selection.location)
        guard before.trimmingCharacters(in: .whitespaces) == "```", Edit.isBlank(after),
              MarkdownFenceScanner.openFence(in: text, before: line.range.location, indentation: .anyWhitespace) == nil
        else { return nil }
        let indent = (line.text as NSString).substring(to: Edit.leadingWhitespaceLength(in: line.text))
        let nl = Edit.insertedLineTerminator(on: line, in: text)
        return MarkdownEditResult(
            selection, "\(nl)\(indent)\(nl)\(indent)```",
            sel: NSRange(selection.location + (nl as NSString).length + (indent as NSString).length, 0)
        )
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
