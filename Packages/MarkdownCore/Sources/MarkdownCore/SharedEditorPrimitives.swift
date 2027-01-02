import CoreGraphics
import Foundation

/// Gutter width in digits with hysteresis around powers of ten.
public enum LineNumberGutterDigits {
    public static let minimum = 3
    public static func required(forLineCount lineCount: Int) -> Int {
        max(minimum, String(max(lineCount, 1)).count)
    }

    public static func next(forLineCount lineCount: Int, current: Int?) -> Int {
        let req = required(forLineCount: lineCount)
        return current.map { req < $0 && lineCount >= shrinkThreshold(below: $0) ? $0 : req } ?? req
    }

    public static func shrinkThreshold(below digits: Int) -> Int {
        (0 ..< max(digits - 1, 0)).reduce(1) { acc, _ in acc * 10 } * 9 / 10
    }
}

/// Platform-independent gutter label computation shared by macOS and iOS editors.
public enum LineNumberGutterLayout {
    public struct Line: Equatable, Sendable {
        public var frame: CGRect, baseline: CGFloat
        public init(frame: CGRect, baseline: CGFloat) {
            self.frame = frame
            self.baseline = baseline
        }
    }

    public struct Fragment: Equatable, Sendable {
        public var location: Int, firstLine: Line?, bodyFrame: CGRect?, extraLine: Line?
        public init(location: Int, firstLine: Line? = nil, bodyFrame: CGRect? = nil, extraLine: Line? = nil) {
            self.location = location
            self.firstLine = firstLine
            self.bodyFrame = bodyFrame
            self.extraLine = extraLine
        }
    }

    public struct Label: Equatable, Sendable {
        public var number: Int, baseline: CGFloat, frame: CGRect, isCurrent: Bool
        public init(number: Int, baseline: CGFloat, frame: CGRect, isCurrent: Bool) {
            self.number = number
            self.baseline = baseline
            self.frame = frame
            self.isCurrent = isCurrent
        }
    }

    public static func labels(for fragments: [Fragment], lineIndex: SourceLineIndex, selection: NSRange?) -> [Label] {
        let cur = currentLineRange(for: selection, in: lineIndex)
        var out: [Label] = []
        out.reserveCapacity(fragments.count)
        func add(_ line: Line?, _ off: Int, _ frame: CGRect? = nil) {
            guard let line, let num = lineNumber(startingAt: off, in: lineIndex) else { return }
            out.append(Label(
                number: num,
                baseline: line.baseline,
                frame: frame ?? line.frame,
                isCurrent: cur?.contains(num) == true
            ))
        }
        for frag in fragments {
            add(frag.firstLine, frag.location, frag.bodyFrame)
            add(frag.extraLine, lineIndex.textUTF16Count)
        }
        return out
    }

    public static func lineNumber(startingAt offset: Int, in lineIndex: SourceLineIndex) -> Int? {
        guard offset >= 0, offset <= lineIndex.textUTF16Count else { return nil }
        let line = lineIndex.oneBasedLine(containingUTF16Offset: offset)
        return lineIndex.utf16Offset(forOneBasedLine: line) == offset ? line : nil
    }

    public static func currentLineRange(for selection: NSRange?, in lineIndex: SourceLineIndex) -> ClosedRange<Int>? {
        guard let sel = selection, sel.location != NSNotFound, sel.location >= 0 else { return nil }
        let first = lineIndex.oneBasedLine(containingUTF16Offset: sel.location)
        let last = sel.length > 0 ? lineIndex.oneBasedLine(containingUTF16Offset: max(
            sel.location,
            NSMaxRange(sel) - 1
        )) : first
        return first ... max(first, last)
    }
}

/// Padded highlight viewport tracker shared by macOS and iOS source highlighters.
public struct HighlightViewportWindow: Equatable, Sendable {
    public private(set) var visibleRange: NSRange?, requestedRange: NSRange?
    public init(visibleRange: NSRange? = nil, requestedRange: NSRange? = nil) {
        self.visibleRange = visibleRange
        self.requestedRange = requestedRange
    }

    public mutating func update(_ range: NSRange) -> Bool {
        guard range.fits(inUTF16Length: .max), range.length > 0, range != visibleRange else { return false }
        visibleRange = range
        return requestedRange.map { range.location < $0.location || NSMaxRange(range) > NSMaxRange($0) } ?? true
    }

    public mutating func didBeginRequest(range: NSRange) {
        requestedRange = range
    }

    public mutating func didComplete(range: NSRange) {
        requestedRange = range
    }

    public static func padded(_ range: NSRange) -> NSRange {
        guard range.fits(inUTF16Length: .max) else { return NSRange(0, 0) }
        let pad = max(1024, min(4096, range.length / 2)), start = max(0, range.location - pad), end = NSMaxRange(range)
        return NSRange(start, end + min(pad, Int.max - end) - start)
    }
}
