import AppKit
import STTextView

/// Maps a pointer location to a raw UTF-16 caret offset in Experimental WYSIWYG by visiting
/// only the laid-out TextKit viewport (or a small band around the point on cache miss).
enum WYSIWYGPointerHitTest {
    struct Result: Equatable {
        let offset: Int?
        let laidOutBand: Bool
        let visitedFragments: Int
    }

    static let bandReachInLines: CGFloat = 3

    @MainActor
    static func characterIndex(at point: CGPoint, in textView: STTextView) -> Result {
        let viewport = viewportScan(at: point, in: textView)
        if let offset = viewport.offset {
            return Result(offset: offset, laidOutBand: false, visitedFragments: viewport.visited)
        }
        let band = bandScan(at: point, in: textView)
        return Result(offset: band.offset, laidOutBand: true, visitedFragments: viewport.visited + band.visited)
    }

    @MainActor
    private static func viewportScan(at point: CGPoint, in textView: STTextView) -> (offset: Int?, visited: Int) {
        let documentRange = textView.textContentManager.documentRange
        guard let viewportRange = textView.textLayoutManager.textViewportLayoutController.viewportRange,
              viewportRange.location.compare(documentRange.endLocation) != .orderedDescending
        else { return (nil, 0) }
        return scan(
            from: viewportRange.location, before: viewportRange.endLocation, maxY: .infinity, at: point, in: textView
        )
    }

    @MainActor
    private static func bandScan(at point: CGPoint, in textView: STTextView) -> (offset: Int?, visited: Int) {
        let layoutManager = textView.textLayoutManager
        let font = textView.font
        let reach = bandReachInLines * (font.ascender - font.descender + font.leading)
            * max(textView.defaultParagraphStyle.lineHeightMultiple, 1)
        let minY = max(0, point.y - reach)
        let band = CGRect(
            x: 0,
            y: minY,
            width: textView.textContainer.size.width,
            height: max(point.y + reach - minY, 1)
        )
        let next = textView.viewportBounds(for: layoutManager.textViewportLayoutController)
        let layoutMinY = (next.minY ... next.maxY).contains(point.y) ? min(next.minY, band.minY) : band.minY
        layoutManager.ensureLayout(for: CGRect(x: 0, y: layoutMinY, width: band.width, height: band.maxY - layoutMinY))
        guard let start = layoutManager.textLayoutFragment(for: band.origin)
            ?? lastFragment(above: band, in: layoutManager)
        else { return (nil, 0) }
        return scan(from: start.rangeInElement.location, before: nil, maxY: band.maxY, at: point, in: textView)
    }

    @MainActor
    private static func lastFragment(above band: CGRect,
                                     in layoutManager: NSTextLayoutManager) -> NSTextLayoutFragment?
    {
        var last: NSTextLayoutFragment?
        layoutManager.enumerateTextLayoutFragments(from: nil, options: [.reverse]) { fragment in
            last = fragment
            return false
        }
        guard let last, last.state == .layoutAvailable, last.layoutFragmentFrame.maxY <= band.minY else { return nil }
        return last
    }

    @MainActor
    private static func scan(
        from location: NSTextLocation,
        before end: NSTextLocation?,
        maxY: CGFloat,
        at point: CGPoint,
        in textView: STTextView
    ) -> (offset: Int?, visited: Int) {
        let contentManager = textView.textContentManager
        var scan = NearestLineScan(point: point)
        var stopped = false
        textView.textLayoutManager.enumerateTextLayoutFragments(from: location) { fragment in
            let isPastEnd = end.map { fragment.rangeInElement.location.compare($0) != .orderedAscending } ?? false
            stopped = isPastEnd || fragment.layoutFragmentFrame.minY > maxY || fragment.state != .layoutAvailable
                || !scan.visit(fragment)
            return !stopped
        }
        let startsDocument = location.compare(contentManager.documentRange.location) != .orderedDescending
        let coversAbove = startsDocument || scan.firstLineMinY.map { point.y >= $0 } == true
        let coversBelow = !stopped || point.y <= scan.lastLineMaxY
        guard let nearest = scan.nearest, coversAbove, coversBelow else { return (nil, scan.visited) }
        return (offset(of: nearest, at: point, in: contentManager), scan.visited)
    }

    private static func offset(
        of nearest: NearestLineScan.Line, at point: CGPoint, in contentManager: NSTextContentManager
    ) -> Int {
        let elementLocation = contentManager.offset(
            from: contentManager.documentRange.location, to: nearest.layoutFragment.rangeInElement.location
        )
        let localPoint = CGPoint(x: point.x - nearest.frame.minX, y: point.y - nearest.frame.minY)
        let lineRange = nearest.lineFragment.characterRange
        let index = afterTabIfPastItsMiddle(
            nearest.lineFragment.characterIndex(for: localPoint), pointX: localPoint.x, in: nearest.lineFragment
        )
        return elementLocation + min(max(index, lineRange.location), NSMaxRange(lineRange))
    }

    private static func afterTabIfPastItsMiddle(
        _ index: Int, pointX: CGFloat, in lineFragment: NSTextLineFragment
    ) -> Int {
        let attributed = lineFragment.attributedString
        guard index >= lineFragment.characterRange.location,
              index < NSMaxRange(lineFragment.characterRange),
              index < attributed.length,
              (attributed.string as NSString).character(at: index) == 0x0009
        else { return index }
        let start = lineFragment.locationForCharacter(at: index).x
        let end = lineFragment.locationForCharacter(at: index + 1).x
        return end > start && pointX >= (start + end) / 2 ? index + 1 : index
    }
}

private struct NearestLineScan {
    struct Line {
        let distance: CGFloat
        let lineFragment: NSTextLineFragment
        let frame: CGRect
        let layoutFragment: NSTextLayoutFragment
    }

    let point: CGPoint
    private(set) var nearest: Line?
    private(set) var visited = 0
    private(set) var firstLineMinY: CGFloat?
    private(set) var lastLineMaxY = -CGFloat.infinity

    mutating func visit(_ fragment: NSTextLayoutFragment) -> Bool {
        visited += 1
        let origin = fragment.layoutFragmentFrame.origin
        for lineFragment in fragment.textLineFragments {
            let frame = lineFragment.typographicBounds.offsetBy(dx: origin.x, dy: origin.y)
            firstLineMinY = firstLineMinY ?? frame.minY
            lastLineMaxY = max(lastLineMaxY, frame.maxY)
            let distance: CGFloat = point.y < frame.minY
                ? frame.minY - point.y
                : (point.y > frame.maxY ? point.y - frame.maxY : 0)
            if let nearest, distance >= nearest.distance {
                if frame.minY > point.y { return false }
                continue
            }
            nearest = Line(distance: distance, lineFragment: lineFragment, frame: frame, layoutFragment: fragment)
        }
        return true
    }
}
