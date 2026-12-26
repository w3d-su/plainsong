import AppKit
@testable import EditorKit
import STTextView
import XCTest

/// The picture of dragged text starts on top of that text. STTextView's own appeared to the
/// right by the width of the text before the selection. In a wrapped paragraph it showed the
/// lines above the selection and left out the selection's last line.
@MainActor
final class EditorTextDragImageTests: XCTestCase {
    private typealias Support = EditorTextDragTestSupport
    private typealias Fixture = EditorTextDragTestSupport.Fixture

    /// Wraps onto four lines in the fixture's 640 pt.
    private let paragraph = (1 ... 45).map { "word\($0)" }.joined(separator: " ")

    override func tearDown() async throws {
        EditorFindControllerTestSupport.tearDownWindows()
    }

    func testStartOfALine() throws {
        try assertPictureCoversText("one two three four", selecting: "one")
    }

    func testMiddleOfALine() throws {
        try assertPictureCoversText("one two three four", selecting: "three")
        try assertPictureCoversText("first\n\nsecond one two three", selecting: "two")
        try assertPictureCoversText("# A larger heading\n\ntext", selecting: "heading")
        try assertPictureCoversText("你好，世界。再見 🇹🇼 abc", selecting: "再見 🇹🇼 abc")
        try assertPictureCoversText("one שלום עולם two", selecting: "עולם")
    }

    /// The app can show a window in the other appearance than the system's.
    func testTextColorOfTheWindowsAppearance() throws {
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let fixture = try makeFixture("one two three four", textColor: .labelColor)
            fixture.window.appearance = NSAppearance(named: name)
            try assertPictureCoversText(NSRange(location: 8, length: 5), in: fixture)
        }
    }

    /// Text above and below the visible part neither moves the picture nor makes it taller.
    func testSelectionLargerThanTheVisiblePart() throws {
        let source = (1 ... 300).map { "\($0) \(paragraph)" }.joined(separator: "\n")
        let fixture = try makeFixture(source)
        let visibleLine = (source as NSString).range(of: "\n150 ").location + 1
        scroll(fixture, to: visibleLine)
        let selections = [
            NSRange(location: visibleLine - 3000, length: 3050),
            NSRange(location: visibleLine + 20, length: 3000),
            NSRange(location: visibleLine - 3000, length: 6000),
        ]
        for range in selections {
            let item = try assertPictureCoversText(range, in: fixture)
            XCTAssertLessThanOrEqual(item.draggingFrame.height, fixture.scrollView.contentView.bounds.height)
        }
    }

    func testLaterLinesOfAWrappedParagraph() throws {
        let source = "above\n\(paragraph)\nbelow"
        let fixture = try makeFixture(source)
        let lines = try lineStarts(of: paragraph, in: fixture)

        let secondLine = NSRange(location: lines[1], length: 6)
        let middleOfSecondLine = NSRange(location: lines[1] + 20, length: 12)
        let secondToThirdLine = NSRange(location: lines[1] + 20, length: lines[2] - lines[1])
        let secondLineToNextParagraph = NSRange(
            location: lines[1] + 20,
            length: (source as NSString).range(of: "below").location + 3 - lines[1] - 20
        )
        for range in [secondLine, middleOfSecondLine, secondToThirdLine, secondLineToNextParagraph] {
            try assertPictureCoversText(range, in: fixture)
        }
    }

    func testSeveralLines() throws {
        let source = "alpha beta gamma\n\ndelta epsilon\nzeta eta theta"
        try assertPictureCoversText(source, selecting: "gamma\n\ndelta epsilon\nzeta")
        try assertPictureCoversText(source, selecting: "beta gamma\n")
        try assertPictureCoversText(source, selecting: source)
    }

    func testFoldedMarkersBeforeTheText() throws {
        try assertPictureCoversText("a **bold** and *slanted* word\n\ntail", selecting: "word", enableWYSIWYG: true)
    }

    func testScrolledEditorWithLineNumbers() throws {
        let source = (1 ... 300).map { "\($0) \($0.isMultiple(of: 5) ? paragraph : "alpha beta gamma")" }
            .joined(separator: "\n")
        for showsLineNumbers in [false, true] {
            let fixture = try makeFixture(source)
            if showsLineNumbers {
                fixture.textView.setLineNumberGutterStyle(EditorLineNumberGutterTestSupport.style)
                fixture.window.layoutIfNeeded()
                let gutter = try XCTUnwrap(fixture.textView.lineNumberGutter)
                XCTAssertGreaterThan(gutter.frame.width, 0)
            }
            try assertPictureCoversText((source as NSString).range(of: "beta"), in: fixture)

            let line = (source as NSString).range(of: "\n150 ").location + 1
            scroll(fixture, to: line)
            XCTAssertGreaterThan(fixture.scrollView.contentView.bounds.minY, 1000)
            let lines = try lineStarts(of: paragraph, after: line, in: fixture)
            for range in [
                NSRange(location: line + 10, length: 12),
                NSRange(location: lines[1] + 20, length: 12),
                NSRange(location: lines[1] + 20, length: lines[3] - lines[1]),
            ] {
                try assertPictureCoversText(range, in: fixture)
            }
        }
    }

    // MARK: - Editor

    private func makeFixture(
        _ source: String,
        enableWYSIWYG: Bool = false,
        textColor: NSColor = .black
    ) throws -> Fixture {
        let fixture = try Support.makeFixture(
            source, selecting: NSRange(location: 0, length: 0), enableWYSIWYG: enableWYSIWYG
        )
        // As the app sets up its editor: lines wrap, and STTextView raises the taller lines.
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineHeightMultiple = 1.25
        fixture.textView.defaultParagraphStyle = paragraphStyle
        fixture.textView.isHorizontallyResizable = false
        fixture.window.appearance = NSAppearance(named: .aqua)
        fixture.textView.textColor = textColor
        fixture.window.layoutIfNeeded()
        return fixture
    }

    private func scroll(_ fixture: Fixture, to offset: Int) {
        fixture.textView.textSelection = NSRange(location: offset, length: 0)
        fixture.textView.scrollRangeToVisible(NSRange(location: offset, length: 0))
        let clipView = fixture.scrollView.contentView
        // Leaves room below for the wrapped lines.
        clipView.scroll(to: NSPoint(x: clipView.bounds.minX, y: clipView.bounds.minY + 120))
        fixture.scrollView.reflectScrolledClipView(clipView)
        fixture.window.layoutIfNeeded()
    }

    /// The offset each visual line of `text` starts at. Every caller needs four of them.
    private func lineStarts(of text: String, after offset: Int = 0, in fixture: Fixture) throws -> [Int] {
        let source = Support.text(in: fixture) as NSString
        let range = source.range(of: text, range: NSRange(location: offset, length: source.length - offset))
        var starts: [Int] = []
        var lastY: CGFloat?
        for offset in range.location ..< NSMaxRange(range) {
            let lineY = rect(at: offset, in: fixture).midY
            if lastY.map({ abs($0 - lineY) > 4 }) ?? true {
                starts.append(offset)
            }
            lastY = lineY
        }
        return try XCTUnwrap(starts.count >= 4 ? starts : nil, "wrapped onto \(starts.count) lines")
    }

    /// One character in the scroll view's coordinates.
    private func rect(at offset: Int, in fixture: Fixture) -> NSRect {
        let screen = fixture.textView.firstRect(
            forCharacterRange: NSRange(location: offset, length: 1), actualRange: nil
        )
        return fixture.scrollView.convert(fixture.window.convertFromScreen(screen), from: nil)
    }

    /// The rectangles `range` fills: neighbors on a line are joined.
    private func runs(of range: NSRange, in fixture: Fixture) -> [NSRect] {
        (range.location ..< NSMaxRange(range)).reduce(into: []) { runs, offset in
            let rect = rect(at: offset, in: fixture)
            if let last = runs.last, abs(last.minY - rect.minY) < 1,
               abs(last.maxX - rect.minX) < 1 || abs(last.minX - rect.maxX) < 1
            {
                runs[runs.count - 1] = last.union(rect)
            } else {
                runs.append(rect)
            }
        }
    }

    // MARK: - Comparison

    private func assertPictureCoversText(
        _ source: String,
        selecting text: String,
        enableWYSIWYG: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let fixture = try makeFixture(source, enableWYSIWYG: enableWYSIWYG)
        try assertPictureCoversText((source as NSString).range(of: text), in: fixture, file: file, line: line)
    }

    /// Lays the dragged picture over a rendering of the editor and compares the pixels.
    @discardableResult
    private func assertPictureCoversText(
        _ range: NSRange,
        in fixture: Fixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> NSDraggingItem {
        fixture.textView.textSelection = range
        fixture.window.layoutIfNeeded()
        let text = try EditorInk(of: fixture.scrollView).within(runs(of: range, in: fixture))

        let item = try Support.itemOfPressDrag(in: fixture.textView)

        let component = try XCTUnwrap(item.imageComponents?.first, file: file, line: line)
        let image = try XCTUnwrap(component.contents as? NSImage, file: file, line: line)
        let frame = component.frame.offsetBy(dx: item.draggingFrame.minX, dy: item.draggingFrame.minY)
        let picture = try EditorInk(
            of: image,
            at: fixture.scrollView.convert(frame, from: fixture.textView),
            in: fixture.scrollView
        )

        let context = "\(range): the text is at \(text.bounds), its picture at \(picture.bounds)"
        XCTAssertGreaterThan(text.count, 20, context, file: file, line: line)
        // The two renderings can smooth the edge of a glyph differently.
        let allowance = 2 + text.count / 50
        XCTAssertLessThanOrEqual(text.countMissing(from: picture), allowance, context, file: file, line: line)
        XCTAssertLessThanOrEqual(picture.countMissing(from: text), allowance, context, file: file, line: line)
        XCTAssertEqual(Support.selections(in: fixture), [range], file: file, line: line)
        return item
    }
}

/// The pixels of a rendering that stand out from its background: dark on white, or in the dark
/// appearance light on black.
@MainActor
struct EditorInk {
    private let size: NSSize
    private let width: Int
    /// Numbered from the top left corner, row by row.
    private var pixels: Set<Int>

    init(of view: NSView) throws {
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try self.init(in: view, width: rep.pixelsWide, height: rep.pixelsHigh) {
            rep.draw(in: NSRect(origin: .zero, size: view.bounds.size))
        }
    }

    /// `frame` is in the coordinates of `view`, whose rendering has the same size.
    init(of image: NSImage, at frame: NSRect, in view: NSView) throws {
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        let bottom = view.isFlipped ? view.bounds.height - frame.maxY : frame.minY
        try self.init(in: view, width: rep.pixelsWide, height: rep.pixelsHigh) {
            image.draw(in: NSRect(x: frame.minX, y: bottom, width: frame.width, height: frame.height))
        }
    }

    private init(in view: NSView, width: Int, height: Int, drawing: () -> Void) throws {
        let isDark = view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let background: UInt8 = isDark ? 0 : 255
        size = view.bounds.size
        self.width = width
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.setFillColor(gray: isDark ? 0 : 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        drawing()
        NSGraphicsContext.restoreGraphicsState()
        let bytes = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: width * height)
        let blankRow = [UInt8](repeating: background, count: width)
        var pixels: Set<Int> = []
        for row in 0 ..< height where memcmp(bytes + row * width, blankRow, width) != 0 {
            for pixel in row * width ..< (row + 1) * width where (bytes[pixel] < 128) != isDark {
                pixels.insert(pixel)
            }
        }
        self.pixels = pixels
    }

    var count: Int {
        pixels.count
    }

    private var scale: CGFloat {
        CGFloat(width) / size.width
    }

    /// In points from the top left corner, for messages.
    var bounds: NSRect {
        pixels.reduce(NSRect.null) { bounds, pixel in
            bounds.union(NSRect(
                x: CGFloat(pixel % width) / scale,
                y: CGFloat(pixel / width) / scale,
                width: 1 / scale,
                height: 1 / scale
            ))
        }
    }

    /// Only the ink inside `rects`, which count from the top as the text does.
    func within(_ rects: [NSRect]) -> Self {
        var copy = self
        copy.pixels = pixels.filter { pixel in
            let center = NSPoint(
                x: (CGFloat(pixel % width) + 0.5) / scale,
                y: (CGFloat(pixel / width) + 0.5) / scale
            )
            return rects.contains { $0.contains(center) }
        }
        return copy
    }

    /// How many inked pixels have no ink in `other` at the same place or right beside it.
    func countMissing(from other: Self) -> Int {
        pixels.count { pixel in
            !(-1 ... 1).contains { row in
                (-1 ... 1).contains { other.pixels.contains(pixel + row * width + $0) }
            }
        }
    }
}
