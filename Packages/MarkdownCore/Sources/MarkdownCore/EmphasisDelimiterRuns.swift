import Foundation

/// Tells an italic `*` from one that is half of a bold `**` pair, for the inline formatting
/// toggles. Italic on `**word**` must add italic (`***word***`), not take one asterisk off
/// each side and turn bold into italic. A run of one asterisk, or of three or more, does
/// carry italic. Every other delimiter is always the command's own.
enum EmphasisDelimiterRuns {
    /// For a selection that begins and ends with `delimiter`: whether those are a pair the
    /// command may remove.
    static func isOwnPair(_ delimiter: String, inside selection: NSRange, in text: String) -> Bool {
        let leading = length(of: delimiter, in: text, from: selection.location, step: 1)
        let trailing = length(of: delimiter, in: text, from: selection.location + selection.length - 1, step: -1)
        // A selection of nothing but delimiters is an empty pair and is still removed.
        return leading >= selection.length || carriesOwnDelimiter(delimiter, leading, trailing)
    }

    /// For a selection with `delimiter` directly before and after it: whether those are a
    /// pair the command may remove.
    static func isOwnPair(_ delimiter: String, around selection: NSRange, in text: String) -> Bool {
        carriesOwnDelimiter(
            delimiter,
            length(of: delimiter, in: text, from: selection.location - 1, step: -1),
            length(of: delimiter, in: text, from: selection.location + selection.length, step: 1)
        )
    }

    private static func carriesOwnDelimiter(_ delimiter: String, _ firstRun: Int, _ secondRun: Int) -> Bool {
        guard delimiter == "*" else { return true }
        return min(firstRun, secondRun) != 2
    }

    /// The number of consecutive copies of a one-unit `delimiter` from `location`, walking
    /// by `step` (1 forwards, -1 backwards). Longer delimiters have no runs to tell apart.
    private static func length(of delimiter: String, in text: String, from location: Int, step: Int) -> Int {
        guard MarkdownTextEditingSupport.utf16Length(delimiter) == 1 else { return 0 }
        var count = 0
        var cursor = location
        while MarkdownTextEditingSupport.hasString(delimiter, at: cursor, in: text) {
            count += 1
            cursor += step
        }
        return count
    }
}
