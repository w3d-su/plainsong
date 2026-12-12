import Foundation

/// Tells an italic `*` from one that is half of a bold `**` pair, for the inline formatting
/// toggles. Italic on `**word**` must add italic (`***word***`), not take one asterisk off
/// each side and turn bold into italic. A run of one asterisk, or of three or more, does
/// carry italic. Every other delimiter is always the command's own.
enum EmphasisDelimiterRuns {
    /// For a selection that begins and ends with `delimiter`: whether those are a pair the
    /// command may remove.
    static func isOwnPair(_ delimiter: String, inside selection: NSRange, in text: String) -> Bool {
        guard delimiter == "*", selection.length != 2 else { return true }
        return carriesItalic(in: text, first: selection.location, last: NSMaxRange(selection) - 1)
    }

    /// For a selection with `delimiter` directly before and after it: whether those are a
    /// pair the command may remove.
    static func isOwnPair(_ delimiter: String, around selection: NSRange, in text: String) -> Bool {
        delimiter != "*" || carriesItalic(in: text, first: selection.location - 1, last: NSMaxRange(selection))
    }

    private static func carriesItalic(in text: String, first: Int, last: Int) -> Bool {
        let storage = text as NSString
        func isStar(at index: Int) -> Bool {
            index >= 0 && index < storage.length && storage.character(at: index) == 0x2A
        }
        func run(at location: Int) -> Int {
            var count = 1
            for step in [-1, 1] where isStar(at: location + step) {
                count += isStar(at: location + 2 * step) ? 2 : 1
            }
            return count
        }
        return run(at: first) != 2 && run(at: last) != 2
    }
}
