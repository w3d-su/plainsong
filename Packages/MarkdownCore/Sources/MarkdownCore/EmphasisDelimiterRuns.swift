import Foundation

/// Tells an italic `*` from one that is half of a bold `**` pair, for the inline formatting
/// toggles. Italic on `**word**` must add italic (`***word***`), not take one asterisk off
/// each side and turn bold into italic. The shorter of the two runs decides, as it does in
/// CommonMark: two asterisks are bold, while one, or three or more, still carry italic.
/// Every other delimiter is always the command's own.
enum EmphasisDelimiterRuns {
    /// For a selection that begins and ends with `delimiter`: whether those are a pair the
    /// command may remove.
    static func isOwnPair(_ delimiter: String, inside selection: NSRange, in text: String) -> Bool {
        guard delimiter == "*", selection.length != 2 else { return true }
        let first = asteriskRun(in: text, at: selection.location)
        let last = asteriskRun(in: text, at: NSMaxRange(selection) - 1)
        let selected = (text as NSString).substring(with: selection)
        // `*a* and **b**` begins and ends with two different pairs, so neither run may be bold.
        if selected.trimmingCharacters(in: CharacterSet(charactersIn: "*")).contains("*") {
            return first != 2 && last != 2
        }
        return min(first, last) != 2
    }

    /// For a selection with `delimiter` directly before and after it: whether those are a
    /// pair the command may remove.
    static func isOwnPair(_ delimiter: String, around selection: NSRange, in text: String) -> Bool {
        guard delimiter == "*" else { return true }
        let before = asteriskRun(in: text, at: selection.location - 1)
        let after = asteriskRun(in: text, at: NSMaxRange(selection))
        return min(before, after) != 2
    }

    /// The length of the asterisk run holding `location`, looking two characters each way:
    /// enough to tell one, two and more apart.
    private static func asteriskRun(in text: String, at location: Int) -> Int {
        let storage = text as NSString
        func isStar(at index: Int) -> Bool {
            index >= 0 && index < storage.length && storage.character(at: index) == 0x2A
        }
        var count = 1
        for step in [-1, 1] where isStar(at: location + step) {
            count += isStar(at: location + 2 * step) ? 2 : 1
        }
        return count
    }
}
