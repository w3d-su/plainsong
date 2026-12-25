import CoreText
import MarkdownCore
import UIKit

typealias IOSSourceLineIndex = SourceLineIndex

enum IOSLineNumberDigits {
    static let minimum = 3

    static func required(forLineCount lineCount: Int) -> Int {
        max(minimum, String(max(lineCount, 1)).count)
    }

    static func next(forLineCount lineCount: Int, current: Int?) -> Int {
        let required = required(forLineCount: lineCount)
        guard let current, required < current else { return required }
        return lineCount < shrinkThreshold(below: current) ? required : current
    }

    static func shrinkThreshold(below digits: Int) -> Int {
        (0 ..< max(digits - 1, 0)).reduce(1) { acc, _ in acc * 10 } * 9 / 10
    }
}

struct IOSLineNumberLabel: Equatable {
    var number: Int
    var baseline: CGFloat
    var frame: CGRect
    var isCurrent: Bool
}

enum IOSLineNumberLayout {
    struct Fragment: Equatable {
        var location: Int
        var firstBaseline: CGFloat?
        var firstFrame: CGRect?
        var bodyFrame: CGRect?
        var extraBaseline: CGFloat?
        var extraFrame: CGRect?
    }

    private struct DigitWidthCache {
        let fontName: String
        let pointSize: CGFloat
        let width: CGFloat
    }

    @MainActor
    private static var cachedDigitWidth: DigitWidthCache?

    @MainActor
    static func labels(
        in textView: IOSMarkdownTextView,
        lineIndex: IOSSourceLineIndex,
        selection: NSRange,
        ensuresLayout: Bool = false
    ) -> [IOSLineNumberLabel] {
        let fragments = visibleFragments(in: textView, ensuresLayout: ensuresLayout)
        let current = currentLines(selection: selection, lineIndex: lineIndex)
        var labels: [IOSLineNumberLabel] = []
        labels.reserveCapacity(fragments.count)
        for fragment in fragments {
            if let baseline = fragment.firstBaseline, let frame = fragment.bodyFrame ?? fragment.firstFrame,
               let number = lineNumber(startingAt: fragment.location, in: lineIndex)
            {
                labels.append(IOSLineNumberLabel(
                    number: number, baseline: baseline, frame: frame, isCurrent: current?.contains(number) == true
                ))
            }
            if let baseline = fragment.extraBaseline, let frame = fragment.extraFrame,
               let number = lineNumber(startingAt: lineIndex.textUTF16Count, in: lineIndex)
            {
                labels.append(IOSLineNumberLabel(
                    number: number, baseline: baseline, frame: frame, isCurrent: current?.contains(number) == true
                ))
            }
        }
        return labels
    }

    static func lineNumber(startingAt offset: Int, in lineIndex: IOSSourceLineIndex) -> Int? {
        guard offset >= 0, offset <= lineIndex.textUTF16Count else { return nil }
        let line = lineIndex.oneBasedLine(containingUTF16Offset: offset)
        return lineIndex.utf16Offset(forOneBasedLine: line) == offset ? line : nil
    }

    static func currentLines(selection: NSRange, lineIndex: IOSSourceLineIndex) -> ClosedRange<Int>? {
        guard selection.location != NSNotFound, selection.location >= 0 else { return nil }
        let first = lineIndex.oneBasedLine(containingUTF16Offset: selection.location)
        let last = selection.length > 0
            ? lineIndex.oneBasedLine(containingUTF16Offset: max(selection.location, NSMaxRange(selection) - 1))
            : first
        return first ... max(first, last)
    }

    @MainActor
    static func width(lineCount: Int, font: UIFont, digits current: Int?) -> (width: CGFloat, digits: Int) {
        let digits = IOSLineNumberDigits.next(forLineCount: lineCount, current: current)
        let digitWidth: CGFloat
        if let cached = cachedDigitWidth, cached.fontName == font.fontName, cached.pointSize == font.pointSize {
            digitWidth = cached.width
        } else {
            let measured = "0123456789".map { (String($0) as NSString).size(withAttributes: [.font: font]).width }.max()
                ?? font.pointSize
            cachedDigitWidth = DigitWidthCache(fontName: font.fontName, pointSize: font.pointSize, width: measured)
            digitWidth = measured
        }
        return (ceil(CGFloat(digits) * digitWidth) + 18, digits)
    }

    @MainActor
    private static func visibleFragments(in textView: IOSMarkdownTextView, ensuresLayout: Bool) -> [Fragment] {
        guard let layout = textView.textLayoutManager, let content = layout.textContentManager else { return [] }
        let doc = content.documentRange
        if doc.isEmpty {
            let inset = textView.textContainerInset
            let font = textView.font ?? UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            let frame = CGRect(x: inset.left, y: inset.top, width: 1, height: max(font.lineHeight, 1))
            let baseline = inset.top + font.ascender
            return [Fragment(location: 0, firstBaseline: baseline, firstFrame: frame, bodyFrame: frame)]
        }
        let viewport = layout.textViewportLayoutController.viewportRange
        guard let start = viewport?.location ?? (ensuresLayout ? doc.location : nil) else { return [] }
        let minY = textView.contentOffset.y, maxY = minY + textView.bounds.height, inset = textView.textContainerInset
        let textEnd = content.offset(from: doc.location, to: doc.endLocation)
        let options: NSTextLayoutFragment.EnumerationOptions = ensuresLayout
            ? [.ensuresLayout, .ensuresExtraLineFragment] : [.ensuresExtraLineFragment]
        var fragments: [Fragment] = []
        var visited = 0
        layout.enumerateTextLayoutFragments(from: start, options: options) { fragment in
            visited += 1
            if visited > 400 { return false }
            if let viewport, fragment.rangeInElement.location.compare(viewport.endLocation) != .orderedAscending {
                return false
            }
            let frame = fragment.layoutFragmentFrame.offsetBy(dx: inset.left, dy: inset.top)
            if frame.minY > maxY + 2 { return false }
            guard frame.maxY >= minY - 2, fragment.state == .layoutAvailable else { return true }
            let location = content.offset(from: doc.location, to: fragment.rangeInElement.location)
            guard location >= 0, location != NSNotFound else { return true }
            fragments.append(makeFragment(fragment, location: location, frame: frame, textEnd: textEnd))
            return true
        }
        return fragments
    }

    @MainActor
    private static func makeFragment(
        _ fragment: NSTextLayoutFragment, location: Int, frame: CGRect, textEnd: Int
    ) -> Fragment {
        var result = Fragment(location: location)
        for line in fragment.textLineFragments {
            let bounds = line.typographicBounds
            let lineFrame = bounds.offsetBy(dx: frame.minX, dy: frame.minY)
            let baseline = frame.minY + bounds.minY + line.glyphOrigin.y
            if line.characterRange.length == 0, location + line.characterRange.location == textEnd {
                result.extraBaseline = baseline
                result.extraFrame = lineFrame
            } else {
                if result.firstBaseline == nil { result.firstBaseline = baseline; result.firstFrame = lineFrame }
                result.bodyFrame = result.bodyFrame?.union(lineFrame) ?? lineFrame
            }
        }
        return result
    }
}

/// Pinned to the visible left edge; draws cached CTLine numbers without taking hit-tests.
final class IOSLineNumberGutterView: UIView {
    private struct CacheSignature: Equatable {
        let themeID: String
        let style: UIUserInterfaceStyle
        let fontName: String
        let pointSize: CGFloat
    }

    private static let typesetCacheLimit = 1024
    private var typesetCache: [Int: (line: CTLine, width: CGFloat)] = [:]
    private var cacheSignature: CacheSignature?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("IOSLineNumberGutterView is created in code")
    }

    override func draw(_ rect: CGRect) {
        guard let textView = superview as? IOSMarkdownTextView, let editor = textView.editor,
              textView.lineNumberGutterWidth > 0, let context = UIGraphicsGetCurrentContext()
        else { return }
        let labels = editor.currentLineNumberLabels()
        let hairline = 1 / max(traitCollection.displayScale, 1)
        context.setStrokeColor(editor.resolvedAppearanceColor(.separator).cgColor)
        context.setLineWidth(hairline)
        context.move(to: CGPoint(x: bounds.width - hairline, y: rect.minY))
        context.addLine(to: CGPoint(x: bounds.width - hairline, y: rect.maxY))
        context.strokePath()

        let theme = editor.theme
        let sig = CacheSignature(
            themeID: theme.identifier, style: traitCollection.userInterfaceStyle,
            fontName: theme.baseFont.fontName, pointSize: theme.baseFont.pointSize
        )
        if cacheSignature != sig || typesetCache.count > Self.typesetCacheLimit {
            typesetCache.removeAll()
            cacheSignature = sig
        }
        let offsetY = textView.contentOffset.y
        let bandColor = editor.resolvedAppearanceColor(theme.gutterBandColor)
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for label in labels {
            let row = CGRect(
                x: 0, y: label.frame.minY - offsetY,
                width: bounds.width, height: max(label.frame.height, 1)
            )
            guard rect.intersects(row) else { continue }
            if label.isCurrent {
                let band = row.insetBy(dx: 3, dy: 1)
                if band.height > 1 {
                    bandColor.setFill()
                    UIBezierPath(roundedRect: band, cornerRadius: 4).fill()
                }
            }
            let entry = cachedLine(for: label, theme: theme, editor: editor)
            context.textPosition = CGPoint(x: bounds.width - 8 - entry.width, y: label.baseline - offsetY)
            CTLineDraw(entry.line, context)
        }
        context.restoreGState()
    }

    private func cachedLine(
        for label: IOSLineNumberLabel, theme: IOSEditorTheme, editor: IOSSourceEditorController
    ) -> (line: CTLine, width: CGFloat) {
        let key = label.number * 2 + (label.isCurrent ? 1 : 0)
        if let cached = typesetCache[key] { return cached }
        let color = editor.resolvedAppearanceColor(theme.gutterColor(current: label.isCurrent))
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: String(label.number),
            attributes: [.font: theme.baseFont, .foregroundColor: color.cgColor]
        ))
        let entry = (line, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
        typesetCache[key] = entry
        return entry
    }
}

extension IOSSourceEditorController {
    func currentLineNumberLabels() -> [IOSLineNumberLabel] {
        showsLineNumbers
            ? IOSLineNumberLayout.labels(in: textView, lineIndex: lineIndex, selection: textView.selectedRange)
            : []
    }

    func lineNumberLabels() -> [IOSLineNumberLabel] {
        guard showsLineNumbers else { return [] }
        textView.layoutIfNeeded()
        return IOSLineNumberLayout.labels(
            in: textView, lineIndex: lineIndex, selection: textView.selectedRange, ensuresLayout: true
        )
    }

    /// Reads `storage.mutableString` directly (O(edit), zero full-buffer String bridge).
    @objc func textStorageDidProcessEditing(_ notification: Notification) {
        let storage = textView.textStorage
        guard notification.object as AnyObject === storage,
              storage.editedMask.contains(.editedCharacters)
        else { return }
        let edited = storage.editedRange
        let previousLength = edited.length - storage.changeInLength
        let source = storage.mutableString
        guard edited.location != NSNotFound, previousLength >= 0, NSMaxRange(edited) <= source.length,
              lineIndex.replaceCharacters(
                  in: NSRange(location: edited.location, length: previousLength),
                  with: source.substring(with: edited)
              ),
              lineIndex.textUTF16Count == source.length
        else {
            lineIndex = IOSSourceLineIndex(utf16: source)
            return
        }
    }

    func rebuildLineIndex() {
        lineIndex = IOSSourceLineIndex(utf16: textView.textStorage.mutableString)
        applyLineNumberChrome()
    }

    func applyLineNumberChrome() {
        needsLineNumberChrome = textView.markedTextRange != nil
        guard !needsLineNumberChrome else { return }
        let metrics = showsLineNumbers
            ? IOSLineNumberLayout.width(lineCount: lineIndex.lineCount, font: theme.baseFont, digits: gutterDigits)
            : (width: CGFloat(0), digits: gutterDigits ?? IOSLineNumberDigits.minimum)
        if showsLineNumbers { gutterDigits = metrics.digits }
        isAdjustingSelection = true
        defer { isAdjustingSelection = false }
        textView.applyLineNumberGutter(width: metrics.width, background: resolvedAppearanceColor(theme.background))
    }
}
