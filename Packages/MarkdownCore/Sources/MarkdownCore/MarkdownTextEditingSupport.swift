import Foundation

struct MarkdownLine {
    let range: NSRange
    let fullRange: NSRange
    let text: String

    var endLocation: Int {
        range.location + range.length
    }

    var fullEndLocation: Int {
        fullRange.location + fullRange.length
    }

    var terminatorRange: NSRange {
        NSRange(location: endLocation, length: fullEndLocation - endLocation)
    }
}

enum MarkdownTextEditingSupport {
    static func line(containing location: Int, in text: String) -> MarkdownLine {
        line(containing: location, in: text as NSString)
    }

    static func line(containing location: Int, in storage: NSString) -> MarkdownLine {
        let length = storage.length
        let clampedLocation = min(max(location, 0), length)

        var lineStart = clampedLocation
        if lineStart > 0, lineStart == length, isNewline(storage.character(at: lineStart - 1)) {
            return MarkdownLine(
                range: NSRange(location: length, length: 0),
                fullRange: NSRange(location: length, length: 0),
                text: ""
            )
        }

        while lineStart > 0, !isNewline(storage.character(at: lineStart - 1)) {
            lineStart -= 1
        }

        var lineEnd = clampedLocation
        while lineEnd < length, !isNewline(storage.character(at: lineEnd)) {
            lineEnd += 1
        }

        var fullEnd = lineEnd
        if fullEnd < length {
            let isCRLF = storage.character(at: fullEnd) == 13 &&
                fullEnd + 1 < length &&
                storage.character(at: fullEnd + 1) == 10
            if isCRLF {
                fullEnd += 2
            } else {
                fullEnd += 1
            }
        }

        let range = NSRange(location: lineStart, length: lineEnd - lineStart)
        return MarkdownLine(
            range: range,
            fullRange: NSRange(location: lineStart, length: fullEnd - lineStart),
            text: storage.substring(with: range)
        )
    }

    /// The line that ends where `line` begins, or `nil` for the first line. Probing one
    /// unit back from a CRLF line start lands on the `\n` of the pair, which
    /// `line(containing:)` reads as an empty line, so the probe steps over the `\r` too.
    static func line(before line: MarkdownLine, in storage: NSString) -> MarkdownLine? {
        let start = line.range.location
        guard start > 0 else { return nil }
        var probe = start - 1
        if probe > 0, storage.character(at: probe) == 10, storage.character(at: probe - 1) == 13 {
            probe -= 1
        }
        return self.line(containing: probe, in: storage)
    }

    static func lines(overlapping selection: NSRange, in text: String) -> [MarkdownLine] {
        let storage = text as NSString
        let length = storage.length
        let start = min(max(selection.location, 0), length)
        let end = start + min(max(selection.length, 0), length - start)

        var lines: [MarkdownLine] = []
        var cursor = start
        repeat {
            let nextLine = line(containing: cursor, in: storage)
            lines.append(nextLine)
            let nextCursor = nextLine.fullEndLocation
            guard nextCursor > cursor else { break }
            cursor = nextCursor
        } while cursor < end

        return lines
    }

    static func substring(_ range: NSRange, in text: String) -> String {
        (text as NSString).substring(with: range)
    }

    static func lineTerminator(after line: MarkdownLine, in text: String) -> String {
        substring(line.terminatorRange, in: text)
    }

    /// The terminator a helper inserts to start a new line on `line`: the line's own
    /// terminator, else (the last line has none) the previous line's, else `\n`. Using the
    /// surrounding terminator keeps CRLF and CR documents from gaining mixed line endings.
    static func insertedLineTerminator(on line: MarkdownLine, in text: String) -> String {
        let own = lineTerminator(after: line, in: text)
        if !own.isEmpty { return own }

        let storage = text as NSString
        let start = line.range.location
        guard start > 0 else { return "\n" }
        switch storage.character(at: start - 1) {
        case 10:
            return start > 1 && storage.character(at: start - 2) == 13 ? "\r\n" : "\n"
        case 13:
            return "\r"
        default:
            return "\n"
        }
    }

    static func replacementRange(covering lines: [MarkdownLine]) -> NSRange? {
        guard let firstLine = lines.first, let lastLine = lines.last else { return nil }
        return NSRange(
            location: firstLine.range.location,
            length: lastLine.endLocation - firstLine.range.location
        )
    }

    static func joinedLineText(
        _ lines: [MarkdownLine],
        in text: String,
        transform: (MarkdownLine) -> String
    ) -> String {
        var transformed = ""
        for (index, line) in lines.enumerated() {
            transformed += transform(line)
            if index < lines.count - 1 {
                transformed += lineTerminator(after: line, in: text)
            }
        }
        return transformed
    }

    static func character(at location: Int, in text: String) -> String? {
        let storage = text as NSString
        guard location >= 0, location < storage.length else { return nil }
        return storage.substring(with: NSRange(location: location, length: 1))
    }

    static func hasString(_ candidate: String, at location: Int, in text: String) -> Bool {
        let storage = text as NSString
        let length = (candidate as NSString).length
        guard location >= 0, location + length <= storage.length else { return false }
        return storage.substring(with: NSRange(location: location, length: length)) == candidate
    }

    static func replacement(
        range: NSRange,
        string: String,
        selection: NSRange
    ) -> MarkdownEditResult {
        MarkdownEditResult(replacementRange: range, replacementString: string, newSelection: selection)
    }

    static func utf16Length(_ string: String) -> Int {
        (string as NSString).length
    }

    static func clamped(_ range: NSRange, to text: String) -> NSRange {
        let length = (text as NSString).length
        let location = min(max(range.location, 0), length)
        return NSRange(location: location, length: min(max(range.length, 0), length - location))
    }

    static func leadingWhitespaceLength(in line: String) -> Int {
        var length = 0
        for unit in line.utf16 {
            if unit == 32 || unit == 9 {
                length += 1
            } else {
                break
            }
        }
        return length
    }

    static func trimSpaces(_ string: String) -> String {
        string.trimmingCharacters(in: .whitespaces)
    }

    static func isBlank(_ string: String) -> Bool {
        string.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func isNewline(_ unit: unichar) -> Bool {
        unit == 10 || unit == 13
    }
}
