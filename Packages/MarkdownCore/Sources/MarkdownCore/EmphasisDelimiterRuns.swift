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
    /// pair the command may remove.
    static func isOwnPair(_ delimiter: String, around selection: NSRange, in text: String) -> Bool {
        guard delimiter == "*" else { return true }
        return carriesItalic(run(in: text, at: selection.location - 1), run(in: text, at: NSMaxRange(selection)))
    }

    /// Whether text between two delimiters closes one span and opens another (`a** and **b`), so
    /// removing the outer pair would leave malformed text. A run touching either edge belongs to
    /// the outer delimiters, and a longer asterisk run is bold rather than an italic boundary.
    static func separatesSpans(_ delimiter: String, in content: String) -> Bool {
        guard delimiter == "*" else { return content.contains(delimiter) }
        let units = Array(content.utf16)
        var index = 0
        while index < units.count {
            guard units[index] == 0x2A else {
                index += units[index] == 0x5C ? 2 : 1
                continue
            }
            let end = units.runEnd(from: index)
            if end - index == 1, index > 0, end < units.count,
               let run = MarkdownDelimiterRun(in: units, from: index, to: end),
               run.canOpen || run.canClose
            {
                return true
            }
            index = end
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
