import Foundation

/// Tells an italic `*` from one that is half of a bold `**` pair, for the inline formatting
/// toggles. Italic on `**word**` must add italic (`***word***`), not take one asterisk off
/// each side and turn bold into italic. The shorter of the two runs decides, as it does in
/// CommonMark: two asterisks are bold, while one, or three or more, still carry italic. A
/// backslash-escaped `\*` is text. Every other delimiter is always the command's own.
enum EmphasisDelimiterRuns {
    /// For a selection that begins and ends with `delimiter`: whether those are a pair the
    /// command may remove.
    static func isOwnPair(_ delimiter: String, inside selection: NSRange, in text: String) -> Bool {
        guard delimiter == "*", selection.length != 2 else { return true }
        let first = run(in: text, at: selection.location)
        let last = run(in: text, at: NSMaxRange(selection) - 1)
        // `*a* and **b**` begins and ends with two different pairs, so neither run may be bold.
        if first == 2 || last == 2, runCount(in: (text as NSString).substring(with: selection)) > 2 {
            return false
        }
        return carriesItalic(first, last)
    }

    /// For a selection with `delimiter` directly before and after it: whether those are a
    /// pair the command may remove. Around separate spans (`**a* and *b**`) a single `*` is a pair
    /// of its own, although it forms one run with the `*` of the span next to it.
    static func isOwnPair(
        _ delimiter: String, around selection: NSRange, in text: String, holdsSeparateSpans: Bool
    ) -> Bool {
        guard delimiter == "*" else { return true }
        let storage = text as NSString, before = selection.location - 1, after = NSMaxRange(selection)
        if holdsSeparateSpans, isDelimiter(in: storage, at: before), !isDelimiter(in: storage, at: before - 1),
           isDelimiter(in: storage, at: after), !isDelimiter(in: storage, at: after + 1) { return true }
        return carriesItalic(run(in: text, at: before), run(in: text, at: after))
    }

    /// Whether `content`, the text between two delimiters, closes the first one and opens the last
    /// one (`a** and **b`). Those are then no pair, and removing them would leave malformed text.
    /// A span nested in `content` separates nothing, a run touching either edge belongs to the
    /// outer delimiters, and a longer asterisk run is bold rather than an italic boundary.
    static func separatesSpans(_ delimiter: String, in content: String) -> Bool {
        let units = Array(content.utf16)
        if delimiter == "`" {
            return units.indices.dropFirst().dropLast().contains {
                units[$0] == 0x60 && units[$0 - 1] != 0x60 && units[$0 + 1] != 0x60
            }
        }
        var scan = MarkdownInlineScan(text: units, breaks: [], fileKind: .markdown), openSpans = 0
        scan.run()
        for run in scan.runs where run.marker == delimiter.utf16.first && run.position > 0
            && run.position + run.length < units.count && (run.length > 1) == (delimiter.utf16.count > 1)
        {
            if run.canClose {
                if openSpans == 0 { return true }
                openSpans -= 1
            } else if run.canOpen {
                openSpans += 1
            }
        }
        return false
    }

    private static func carriesItalic(_ first: Int, _ last: Int) -> Bool {
        let shorter = min(first, last)
        return shorter == 1 || shorter > 2
    }

    /// The length of the asterisk run holding `location`, looking two characters each way:
    /// enough to tell one, two and more apart. Zero when that asterisk is escaped.
    private static func run(in text: String, at location: Int) -> Int {
        let storage = text as NSString
        guard isDelimiter(in: storage, at: location) else { return 0 }
        var count = 1
        for step in [-1, 1] where isDelimiter(in: storage, at: location + step) {
            count += isDelimiter(in: storage, at: location + 2 * step) ? 2 : 1
        }
        return count
    }

    private static func isDelimiter(in storage: NSString, at index: Int) -> Bool {
        guard index >= 0, index < storage.length, storage.character(at: index) == 0x2A else { return false }
        var start = index
        while start > 0, storage.character(at: start - 1) == 0x5C {
            start -= 1
        }
        return (index - start).isMultiple(of: 2)
    }

    private static func runCount(in selected: String) -> Int {
        var count = 0
        var isEscaped = false
        var isInRun = false
        for unit in selected.utf16 {
            let isStar = unit == 0x2A && !isEscaped
            if isStar, !isInRun { count += 1 }
            isInRun = isStar
            isEscaped = unit == 0x5C && !isEscaped
        }
        return count
    }
}
