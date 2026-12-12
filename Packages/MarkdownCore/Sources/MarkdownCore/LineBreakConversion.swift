import Foundation

/// A source rewrite of the line breaks inside paragraphs (Format ▸ Line Breaks).
public enum LineBreakConversionOperation: Equatable, Sendable, CaseIterable {
    /// Appends a backslash to each soft line break, making it a hard break (`\`, the
    /// owner's choice over two trailing spaces).
    case softToHard
    /// Removes each hard break's backslash or trailing spaces, leaving a soft break.
    case hardToSoft
    /// Puts a blank line at each soft line break, so each line becomes a paragraph.
    case softToParagraphs
}

/// Which line breaks a conversion considers.
public enum LineBreakConversionScope: Equatable, Sendable {
    case document
    /// The line breaks whose terminator overlaps this UTF-16 range. An empty range
    /// overlaps none; an editor converts the whole document then.
    case selection(NSRange)
}

/// One replacement, in UTF-16 offsets of the source the conversion was planned on.
public struct LineBreakConversionEdit: Equatable, Sendable {
    public let range: NSRange
    public let replacement: String

    public init(range: NSRange, replacement: String) {
        self.range = range
        self.replacement = replacement
    }
}

/// A line break the operation applies to that the conversion left as it is.
public struct LineBreakConversionSkip: Equatable, Sendable {
    public enum Reason: Equatable, Sendable {
        /// The line break is inside a code span, inline math, raw HTML, JSX, an MDX
        /// expression or a link's brackets or destination; or the change would turn the
        /// `*`, `_` or `~` before it into an opening delimiter, or change where a GFM
        /// literal autolink (`www.`, `https://`) ends; or it follows an MDX `<`. For
        /// paragraphs, also when it is inside emphasis, strikethrough or a JSX element
        /// that spans it, or a literal autolink follows later in the paragraph.
        case inlineSyntax
        /// The change would start another block: as the first line of a paragraph, the
        /// next line would be a list item, a block quote, HTML, a definition, MDX ESM or
        /// JSX; without its backslash, a line would be blank, a setext underline, a table
        /// delimiter row or a block start; with one, an empty list item marker such as
        /// `* ` would start a list item. Changing a trailing backslash can also make
        /// a header match a GFM table delimiter row.
        case blockStructure
    }

    /// UTF-16 offset where the line break's terminator starts.
    public let location: Int
    public let reason: Reason

    public init(location: Int, reason: Reason) {
        self.location = location
        self.reason = reason
    }
}

/// The edits a line-break conversion plans, for an editor to preview and then apply as
/// one change and one Undo step. Edits are in ascending source order and never overlap.
public struct LineBreakConversion: Equatable, Sendable {
    public let operation: LineBreakConversionOperation
    public let edits: [LineBreakConversionEdit]
    public let skippedLineBreaks: [LineBreakConversionSkip]

    public init(
        operation: LineBreakConversionOperation,
        edits: [LineBreakConversionEdit],
        skippedLineBreaks: [LineBreakConversionSkip]
    ) {
        self.operation = operation
        self.edits = edits
        self.skippedLineBreaks = skippedLineBreaks
    }

    /// One edit per converted line break.
    public var convertedLineBreakCount: Int {
        edits.count
    }

    public var isEmpty: Bool {
        edits.isEmpty
    }

    /// `source` with every edit applied. `source` must be the text the conversion was
    /// planned on.
    public func applied(to source: String) -> String {
        let length = (source as NSString).length
        return replacing(NSRange(location: 0, length: length), in: source)
    }

    /// One replacement spanning the first edit to the last, so an editor can apply the
    /// conversion as a single text change; `nil` when there is nothing to change.
    public func combinedEdit(in source: String) -> LineBreakConversionEdit? {
        guard let first = edits.first, let last = edits.last else { return nil }
        let range = NSRange(location: first.range.location, length: NSMaxRange(last.range) - first.range.location)
        return LineBreakConversionEdit(range: range, replacement: replacing(range, in: source))
    }

    /// Where each edit's replacement lies in the converted text, in UTF-16 offsets.
    public var convertedRanges: [NSRange] {
        var delta = 0
        return edits.map { edit in
            let length = (edit.replacement as NSString).length
            defer { delta += length - edit.range.length }
            return NSRange(location: edit.range.location + delta, length: length)
        }
    }

    /// Maps a range of the source, such as the selection, into the converted text.
    /// Text inserted where the range ends is included and text inserted where it starts
    /// is not, so a selection keeps covering what it covered; a caret at an insertion
    /// point moves past the inserted text, as typing there would.
    public func convertedRange(for range: NSRange) -> NSRange {
        guard range.location != NSNotFound else { return range }
        let start = convertedOffset(for: range.location, isEnd: false)
        guard range.length > 0 else { return NSRange(location: start, length: 0) }
        let end = convertedOffset(for: NSMaxRange(range), isEnd: true)
        return NSRange(location: start, length: max(0, end - start))
    }

    private func convertedOffset(for offset: Int, isEnd: Bool) -> Int {
        var delta = 0
        for edit in edits {
            let start = edit.range.location
            let length = (edit.replacement as NSString).length
            if offset < start {
                return offset + delta
            }
            if edit.range.length == 0, offset == start {
                return start + delta + length
            }
            if offset == start {
                return start + delta
            }
            if offset < NSMaxRange(edit.range) {
                // Inside replaced text: a start takes in the whole replacement, an end
                // all of it too.
                return start + delta + (isEnd ? length : 0)
            }
            delta += length - edit.range.length
        }
        return offset + delta
    }

    /// `range` of `source` with the edits inside it applied.
    private func replacing(_ range: NSRange, in source: String) -> String {
        let storage = source as NSString
        var result = ""
        var cursor = range.location
        for edit in edits where edit.range.location >= range.location && NSMaxRange(edit.range) <= NSMaxRange(range) {
            result += storage.substring(with: NSRange(location: cursor, length: edit.range.location - cursor))
            result += edit.replacement
            cursor = NSMaxRange(edit.range)
        }
        result += storage.substring(with: NSRange(location: cursor, length: NSMaxRange(range) - cursor))
        return result
    }
}
