import CoreGraphics
import Foundation

/// Gutter width in digits with hysteresis around powers of ten.
public enum LineNumberGutterDigits {
    public static let minimum = 3

    public static func required(forLineCount lineCount: Int) -> Int {
        max(minimum, String(max(lineCount, 1)).count)
    }

    public static func next(forLineCount lineCount: Int, current: Int?) -> Int {
        let required = required(forLineCount: lineCount)
        guard let current, required < current else { return required }
        return lineCount < shrinkThreshold(below: current) ? required : current
    }

    public static func shrinkThreshold(below digits: Int) -> Int {
        var limit = 1
        for _ in 0 ..< max(digits - 1, 0) {
            limit *= 10
        }
        return limit * 9 / 10
    }
}

/// Platform-independent gutter label computation shared by macOS and iOS editors.
public enum LineNumberGutterLayout {
    public struct Line: Equatable, Sendable {
        public var frame: CGRect
        public var baseline: CGFloat

        public init(frame: CGRect, baseline: CGFloat) {
            self.frame = frame
            self.baseline = baseline
        }
    }

    public struct Fragment: Equatable, Sendable {
        public var location: Int
        public var firstLine: Line?
        public var bodyFrame: CGRect?
        public var extraLine: Line?

        public init(location: Int, firstLine: Line? = nil, bodyFrame: CGRect? = nil, extraLine: Line? = nil) {
            self.location = location
            self.firstLine = firstLine
            self.bodyFrame = bodyFrame
            self.extraLine = extraLine
        }
    }

    public struct Label: Equatable, Sendable {
        public var number: Int
        public var baseline: CGFloat
        public var frame: CGRect
        public var isCurrent: Bool

        public init(number: Int, baseline: CGFloat, frame: CGRect, isCurrent: Bool) {
            self.number = number
            self.baseline = baseline
            self.frame = frame
            self.isCurrent = isCurrent
        }
    }

    public static func labels(
        for fragments: [Fragment],
        lineIndex: SourceLineIndex,
        selection: NSRange?
    ) -> [Label] {
        let currentLines = currentLineRange(for: selection, in: lineIndex)
        var result: [Label] = []
        result.reserveCapacity(fragments.count)
        for fragment in fragments {
            if let firstLine = fragment.firstLine,
               let number = lineNumber(startingAt: fragment.location, in: lineIndex)
            {
                result.append(Label(
                    number: number,
                    baseline: firstLine.baseline,
                    frame: fragment.bodyFrame ?? firstLine.frame,
                    isCurrent: currentLines?.contains(number) == true
                ))
            }
            if let extraLine = fragment.extraLine,
               let number = lineNumber(startingAt: lineIndex.textUTF16Count, in: lineIndex)
            {
                result.append(Label(
                    number: number,
                    baseline: extraLine.baseline,
                    frame: extraLine.frame,
                    isCurrent: currentLines?.contains(number) == true
                ))
            }
        }
        return result
    }

    public static func lineNumber(startingAt offset: Int, in lineIndex: SourceLineIndex) -> Int? {
        guard offset >= 0, offset <= lineIndex.textUTF16Count else { return nil }
        let line = lineIndex.oneBasedLine(containingUTF16Offset: offset)
        return lineIndex.utf16Offset(forOneBasedLine: line) == offset ? line : nil
    }

    public static func currentLineRange(for selection: NSRange?, in lineIndex: SourceLineIndex) -> ClosedRange<Int>? {
        guard let selection, selection.location != NSNotFound, selection.location >= 0 else { return nil }
        let first = lineIndex.oneBasedLine(containingUTF16Offset: selection.location)
        let last = selection.length > 0
            ? lineIndex.oneBasedLine(containingUTF16Offset: max(selection.location, NSMaxRange(selection) - 1))
            : first
        return first ... max(first, last)
    }
}

/// Padded highlight viewport tracker shared by macOS and iOS source highlighters.
public struct HighlightViewportWindow: Equatable, Sendable {
    public private(set) var visibleRange: NSRange?
    public private(set) var requestedRange: NSRange?

    public init(visibleRange: NSRange? = nil, requestedRange: NSRange? = nil) {
        self.visibleRange = visibleRange
        self.requestedRange = requestedRange
    }

    public mutating func update(_ range: NSRange) -> Bool {
        guard Self.isValid(range), range.length > 0, range != visibleRange else { return false }
        visibleRange = range
        guard let requestedRange else { return true }
        return range.location < requestedRange.location || NSMaxRange(range) > NSMaxRange(requestedRange)
    }

    public mutating func didBeginRequest(range: NSRange) {
        requestedRange = range
    }

    public mutating func didComplete(range: NSRange) {
        requestedRange = range
    }

    public static func padded(_ range: NSRange) -> NSRange {
        guard isValid(range) else { return NSRange(location: 0, length: 0) }
        let padding = max(1024, min(4096, range.length / 2))
        let start = max(0, range.location - padding)
        let end = NSMaxRange(range)
        let paddedEnd = end + min(padding, Int.max - end)
        return NSRange(location: start, length: paddedEnd - start)
    }

    private static func isValid(_ range: NSRange) -> Bool {
        range.location != NSNotFound && range.location >= 0 && range.length >= 0
            && range.location <= Int.max - range.length
    }
}
