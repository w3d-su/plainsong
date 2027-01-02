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
    /// pair the command may remove. Around separate spans (`**a* and *b**`) only the asterisks outside
    /// the selection count, although they form one run with those of the span next to them.
    static func isOwnPair(
        _ delimiter: String, around selection: NSRange, in text: String, holdsSeparateSpans: Bool
    ) -> Bool {
        guard delimiter == "*" else { return true }
        let before = selection.location - 1, after = NSMaxRange(selection)
        return holdsSeparateSpans
            ? carriesItalic(outerRun(in: text, from: before, step: -1), outerRun(in: text, from: after, step: 1))
            : carriesItalic(run(in: text, at: before), run(in: text, at: after))
    }

    /// Whether `selected`, which begins and ends with `delimiter`, closes the first one and opens the
    /// last one (`**a** and **b**`). Those are then no pair, and removing them would leave malformed
    /// text. A span nested between them separates nothing, a run touching either edge belongs to the
    /// outer delimiters, and a longer asterisk run is bold rather than an italic boundary.
    static func holdsSeparateSpans(_ delimiter: String, in selected: String) -> Bool {
        let units = Array(selected.utf16)
        if delimiter == "`" {
            return units.indices.dropFirst(2).dropLast(2).contains {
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
        // For Italic the two can also be a bold and an italic span, as in `**a** and *b*`.
        guard delimiter == "*" else { return false }
        let spans: [Range<Int>] = MarkdownEmphasisMatcher.matchedSpans(
            runs: scan.runs, inlineLinkTexts: scan.inlineLinkTexts, bracketPairs: scan.bracketPairs
        ) ?? []
        return !spans.contains(0 ..< units.count) && spans.contains { $0.lowerBound == 0 }
            && spans.contains { $0.upperBound == units.count }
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

    /// The unescaped asterisks from `location` on in the direction of `step`, counted up to three.
    private static func outerRun(in text: String, from location: Int, step: Int) -> Int {
        let storage = text as NSString
        return (0 ..< 3).prefix { isDelimiter(in: storage, at: location + $0 * step) }.count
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
