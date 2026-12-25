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
    case bold, italic, strikethrough, inlineCode, link
    case heading(level: Int)
    case paragraph, quote, codeFence, insertInlineMath, insertDisplayMath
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
    public static func shouldHandleBehavior(hasMarkedText: Bool) -> Bool { !hasMarkedText }

    public static func apply(
        _ command: MarkdownEditCommand, to text: String, selection: NSRange, fileKind: FileKind = .markdown
    ) -> MarkdownEditResult? {
        apply(command, source: .text(text), selection: selection, fileKind: fileKind)
    }

    public static func apply(
        _ command: MarkdownEditCommand, in storage: NSMutableAttributedString, selection: NSRange, fileKind: FileKind = .markdown
    ) -> MarkdownEditResult? {
        apply(command, source: .storage(storage), selection: selection, fileKind: fileKind)
    }

    private static func apply(
        _ command: MarkdownEditCommand, source: EditingSource, selection: NSRange, fileKind: FileKind
    ) -> MarkdownEditResult? {
        if !source.contains(selection) {
            guard command == .format(.insertInlineMath) || command == .format(.insertDisplayMath) else { return nil }
        }
        switch command {
        case let .insertNewline(fileKind):
            let text = source.string
            return TableEditing.handleEnter(in: text, selection: selection)
                ?? CodeFenceEditing.handleEnter(in: text, selection: selection)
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
        case let .storage(storage): return selection.fits(inUTF16Length: storage.length)
        case let .text(text):
            let fast = text.utf8.withContiguousStorageIfAvailable { selection.fits(inUTF16Length: $0.count / 3) } == true
            return fast || selection.fits(inUTF16Length: text.utf16.count)
        }
    }
}

struct MarkdownLine {
    let range: NSRange
    let fullRange: NSRange
    let text: String

    var endLocation: Int { range.location + range.length }
    var fullEndLocation: Int { fullRange.location + fullRange.length }
    var terminatorRange: NSRange { NSRange(location: endLocation, length: fullEndLocation - endLocation) }
}

enum MarkdownTextEditingSupport {
    static func line(containing location: Int, in text: String) -> MarkdownLine {
        line(containing: location, in: text as NSString)
    }

    static func line(containing location: Int, in storage: NSString) -> MarkdownLine {
        let length = storage.length
        var probe = min(max(location, 0), length)
        // Step back over `\r` when landing on the `\n` half of a CRLF pair (BUG-11).
        if probe > 0, probe < length, storage.character(at: probe) == 10, storage.character(at: probe - 1) == 13 {
            probe -= 1
        }
        let start = lineStart(before: probe, in: storage)
        var lineEnd = probe
        while lineEnd < length, !isNewline(storage.character(at: lineEnd)) { lineEnd += 1 }
        var fullEnd = lineEnd
        if fullEnd < length {
            fullEnd += (storage.character(at: fullEnd) == 13 && fullEnd + 1 < length && storage.character(at: fullEnd + 1) == 10) ? 2 : 1
        }
        let range = NSRange(location: start, length: lineEnd - start)
        return MarkdownLine(
            range: range, fullRange: NSRange(location: start, length: fullEnd - start),
            text: storage.substring(with: range)
        )
    }

    static func lineStart(before location: Int, in storage: NSString) -> Int {
        var start = location
        while start > 0, !isNewline(storage.character(at: start - 1)) { start -= 1 }
        return start
    }

    static func line(before start: Int, in storage: NSString) -> MarkdownLine? {
        guard start > 0 else { return nil }
        return line(containing: start - 1, in: storage)
    }

    static func lines(overlapping selection: NSRange, in text: String) -> [MarkdownLine] {
        lines(overlapping: selection, in: text as NSString)
    }

    static func lines(overlapping selection: NSRange, in storage: NSString) -> [MarkdownLine] {
        let length = storage.length
        let start = min(max(selection.location, 0), length)
        let end = start + min(max(selection.length, 0), length - start)
        var result: [MarkdownLine] = []
        var cursor = start
        repeat {
            let nextLine = line(containing: cursor, in: storage)
            result.append(nextLine)
            let nextCursor = nextLine.fullEndLocation
            guard nextCursor > cursor else { break }
            cursor = nextCursor
        } while cursor < end
        return result
    }

    static func substring(_ range: NSRange, in text: String) -> String { (text as NSString).substring(with: range) }
    static func lineTerminator(after line: MarkdownLine, in text: String) -> String { substring(line.terminatorRange, in: text) }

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
        return NSRange(location: first.range.location, length: last.endLocation - first.range.location)
    }

    static func joinedLineText(_ lines: [MarkdownLine], in text: String, transform: (MarkdownLine) -> String) -> String {
        let storage = text as NSString
        var output = ""
        for (idx, line) in lines.enumerated() {
            output += transform(line)
            if idx < lines.count - 1 { output += storage.substring(with: line.terminatorRange) }
        }
        return output
    }

    static func hasString(_ candidate: String, at location: Int, in storage: NSString) -> Bool {
        let length = (candidate as NSString).length
        guard location >= 0, location + length <= storage.length else { return false }
        return storage.compare(candidate, options: .literal, range: NSRange(location: location, length: length)) == .orderedSame
    }

    static func replacement(range: NSRange, string: String, selection: NSRange) -> MarkdownEditResult {
        MarkdownEditResult(replacementRange: range, replacementString: string, newSelection: selection)
    }

    static func utf16Length(_ string: String) -> Int { (string as NSString).length }

    static func clamped(_ range: NSRange, to text: String) -> NSRange {
        let length = (text as NSString).length
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }

    static func leadingWhitespaceLength(in line: String) -> Int {
        var length = 0
        for unit in line.utf16 { if unit == 32 || unit == 9 { length += 1 } else { break } }
        return length
    }

    static func trimSpaces(_ string: String) -> String { string.trimmingCharacters(in: .whitespaces) }
    static func isBlank(_ string: String) -> Bool { string.trimmingCharacters(in: .whitespaces).isEmpty }
    private static func isNewline(_ unit: unichar) -> Bool { unit == 10 || unit == 13 }
}

enum AutoPairing {
    static func handleTyping(
        _ input: String, in storage: @autoclosure () -> NSString, selection: NSRange, fileKind: FileKind
    ) -> MarkdownEditResult? {
        guard MarkdownTextEditingSupport.utf16Length(input) == 1 else { return nil }
        guard input != "*" || selection.length > 0 else { return nil }
        if selection.length == 0, isClosing(input, fileKind: fileKind) {
            let source = storage()
            if selection.location < source.length, source.character(at: selection.location) == input.utf16.first {
                return MarkdownTextEditingSupport.replacement(
                    range: selection, string: "", selection: NSRange(location: selection.location + 1, length: 0)
                )
            }
        }
        guard let pair = pair(for: input, fileKind: fileKind) else { return nil }
        if input == "`", selection.length == 0, selection.location >= 2 {
            let source = storage()
            let tick = input.utf16.first
            if source.character(at: selection.location - 1) == tick,
               source.character(at: selection.location - 2) == tick
            { return nil }
        }
        let selected = selection.length > 0 ? storage().substring(with: selection) : ""
        return MarkdownTextEditingSupport.replacement(
            range: selection, string: pair.open + selected + pair.close,
            selection: NSRange(location: selection.location + 1, length: selection.length)
        )
    }

    private static func pair(for input: String, fileKind: FileKind) -> (open: String, close: String)? {
        switch input {
        case "*": ("*", "*")
        case "_": ("_", "_")
        case "`": ("`", "`")
        case "(": ("(", ")")
        case "[": ("[", "]")
        case "{": ("{", "}")
        case "\"": ("\"", "\"")
        case "<" where fileKind == .mdx: ("<", ">")
        default: nil
        }
    }

    private static func isClosing(_ input: String, fileKind: FileKind) -> Bool {
        switch input {
        case "_", "`", ")", "]", "}", "\"": true
        case ">": fileKind == .mdx
        default: false
        }
    }
}

enum CodeFenceEditing {
    static func handleEnter(in text: String, selection: NSRange) -> MarkdownEditResult? {
        guard selection.length == 0 else { return nil }
        let storage = text as NSString
        let line = MarkdownTextEditingSupport.line(containing: selection.location, in: storage)
        let before = storage.substring(with: NSRange(location: line.range.location, length: selection.location - line.range.location))
        let after = storage.substring(with: NSRange(location: selection.location, length: line.endLocation - selection.location))
        let indent = (line.text as NSString).substring(with: NSRange(
            location: 0, length: MarkdownTextEditingSupport.leadingWhitespaceLength(in: line.text)
        ))
        guard MarkdownTextEditingSupport.trimSpaces(before) == "```",
              MarkdownTextEditingSupport.isBlank(after),
              MarkdownFenceScanner.openFence(in: text, before: line.range.location, indentation: .anyWhitespace) == nil
        else { return nil }

        let newline = MarkdownTextEditingSupport.insertedLineTerminator(on: line, in: text)
        let replacement = "\(newline)\(indent)\(newline)\(indent)```"
        return MarkdownTextEditingSupport.replacement(
            range: selection, string: replacement,
            selection: NSRange(
                location: selection.location + MarkdownTextEditingSupport.utf16Length(newline)
                    + MarkdownTextEditingSupport.utf16Length(indent),
                length: 0
            )
        )
    }
}

public enum SmartPaste {
    private static let allowedSchemes: Set<String> = ["http", "https", "mailto", "tel", "ftp"]
    private static let hostRequiredSchemes: Set<String> = ["http", "https", "ftp"]
    private static let destinationDelimiters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "()<>#?"))

    public static func isSingleURL(_ candidate: String) -> Bool {
        guard !candidate.isEmpty,
              candidate.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: candidate),
              let rawScheme = url.scheme, !rawScheme.isEmpty
        else { return false }
        let scheme = rawScheme.lowercased()
        guard allowedSchemes.contains(scheme) else { return false }
        if hostRequiredSchemes.contains(scheme) { return url.host?.isEmpty == false }
        guard let colon = candidate.firstIndex(of: ":") else { return false }
        return !candidate[candidate.index(after: colon)...].isEmpty
    }

    public static func linkReplacement(selection: String, url: String) -> String? {
        guard !selection.isEmpty, isSingleURL(url) else { return nil }
        return "[\(selection)](\(url))"
    }

    public static func imageInsertion(relativePath: String) -> String {
        "![](\(markdownDestination(relativePath)))"
    }

    static func markdownDestination(_ relativePath: String) -> String {
        let sanitized = relativePath
            .replacingOccurrences(of: "\r", with: "%0D")
            .replacingOccurrences(of: "\n", with: "%0A")
        guard sanitized.rangeOfCharacter(from: destinationDelimiters) != nil else { return sanitized }
        var escaped = ""
        escaped.reserveCapacity(sanitized.count + 4)
        for ch in sanitized {
            if ch == "<" { escaped += "\\<" }
            else if ch == ">" { escaped += "\\>" }
            else { escaped.append(ch) }
        }
        var trailingBackslashes = 0
        for ch in escaped.reversed() where ch == "\\" { trailingBackslashes += 1 }
        if trailingBackslashes % 2 == 1 { escaped += "\\" }
        return "<\(escaped)>"
    }
}
