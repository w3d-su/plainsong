import CoreText
import MarkdownCore
import UIKit

typealias IOSSourceLineIndex = SourceLineIndex
typealias IOSLineNumberDigits = LineNumberGutterDigits
typealias IOSLineNumberLabel = LineNumberGutterLayout.Label

enum IOSLineNumberLayout {
    @MainActor private static var cachedDigitWidth: (key: String, width: CGFloat)?

    @MainActor
    static func width(lineCount: Int, font: UIFont, digits current: Int?) -> (width: CGFloat, digits: Int) {
        let digits = IOSLineNumberDigits.next(forLineCount: lineCount, current: current)
        let key = "\(font.fontName)#\(font.pointSize)"
        if let cached = cachedDigitWidth, cached.key == key {
            return (ceil(CGFloat(digits) * cached.width) + 18, digits)
        }
        let maxW = "0123456789".map { (String($0) as NSString).size(withAttributes: [.font: font]).width }.max()
        let unit = maxW ?? font.pointSize
        cachedDigitWidth = (key, unit)
        return (ceil(CGFloat(digits) * unit) + 18, digits)
    }

    @MainActor
    static func visibleFragments(
        in textView: IOSMarkdownTextView, ensuresLayout: Bool
    ) -> [LineNumberGutterLayout.Fragment] {
        guard let layout = textView.textLayoutManager, let content = layout.textContentManager else { return [] }
        let doc = content.documentRange, inset = textView.textContainerInset
        if doc.isEmpty {
            let font = textView.font ?? UIFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            let frame = CGRect(x: inset.left, y: inset.top, width: 1, height: max(font.lineHeight, 1))
            let line = LineNumberGutterLayout.Line(frame: frame, baseline: inset.top + font.ascender)
            return [.init(location: 0, firstLine: line, bodyFrame: frame)]
        }
        let vp = layout.textViewportLayoutController.viewportRange
        guard let start = vp?.location ?? (ensuresLayout ? doc.location : nil) else { return [] }
        let minY = textView.contentOffset.y, maxY = minY + textView.bounds.height
        let textEnd = content.offset(from: doc.location, to: doc.endLocation)
        let opts: NSTextLayoutFragment.EnumerationOptions = ensuresLayout
            ? [.ensuresLayout, .ensuresExtraLineFragment] : [.ensuresExtraLineFragment]
        var fragments: [LineNumberGutterLayout.Fragment] = [], visited = 0
        layout.enumerateTextLayoutFragments(from: start, options: opts) { frag in
            visited += 1
            if visited > 400 { return false }
            if let vp, frag.rangeInElement.location.compare(vp.endLocation) != .orderedAscending { return false }
            let frame = frag.layoutFragmentFrame.offsetBy(dx: inset.left, dy: inset.top)
            if frame.minY > maxY + 2 { return false }
            guard frame.maxY >= minY - 2, frag.state == .layoutAvailable else { return true }
            let loc = content.offset(from: doc.location, to: frag.rangeInElement.location)
            if loc >= 0,
               loc != NSNotFound { fragments.append(makeFragment(frag, loc: loc, frame: frame, end: textEnd)) }
            return true
        }
        return fragments
    }

    /// UIKit's line fragment has no extra-line flag. The blank line after a
    /// trailing newline is the empty text line inside the last paragraph fragment.
    @MainActor
    private static func makeFragment(
        _ frag: NSTextLayoutFragment, loc: Int, frame: CGRect, end: Int
    ) -> LineNumberGutterLayout.Fragment {
        var item = LineNumberGutterLayout.Fragment(location: loc)
        for line in frag.textLineFragments {
            let bounds = line.typographicBounds, org = frame.origin
            let entry = LineNumberGutterLayout.Line(
                frame: bounds.offsetBy(dx: org.x, dy: org.y), baseline: org.y + bounds.minY + line.glyphOrigin.y
            )
            if line.characterRange.length == 0, loc + line.characterRange.location == end {
                item.extraLine = entry
                continue
            }
            item.firstLine = item.firstLine ?? entry
            item.bodyFrame = item.bodyFrame?.union(entry.frame) ?? entry.frame
        }
        return item
    }
}

/// Pinned to the visible left edge; draws cached CTLine numbers without taking hit-tests.
final class IOSLineNumberGutterView: UIView {
    private static let typesetCacheLimit = 1024
    private var typesetCache: [Int: (line: CTLine, width: CGFloat)] = [:], cacheKey: String?

    override func draw(_ rect: CGRect) {
        guard let textView = superview as? IOSMarkdownTextView, let editor = textView.editor,
              textView.lineNumberGutterWidth > 0, let ctx = UIGraphicsGetCurrentContext() else { return }
        let hairline = 1 / max(traitCollection.displayScale, 1), theme = editor.theme, edgeX = bounds.width - hairline
        ctx.setStrokeColor(editor.resolvedAppearanceColor(.separator).cgColor)
        ctx.setLineWidth(hairline)
        ctx.strokeLineSegments(between: [CGPoint(x: edgeX, y: rect.minY), CGPoint(x: edgeX, y: rect.maxY)])

        let style = traitCollection.userInterfaceStyle.rawValue
        let key = "\(theme.identifier)#\(style)#\(theme.baseFont.fontName)#\(theme.baseFont.pointSize)"
        if cacheKey != key || typesetCache.count > Self.typesetCacheLimit {
            typesetCache.removeAll()
            cacheKey = key
        }
        let offY = textView.contentOffset.y, bandColor = editor.resolvedAppearanceColor(.quaternarySystemFill)
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for label in editor.lineNumberLabels(ensuresLayout: false) {
            let row = CGRect(x: 0, y: label.frame.minY - offY, width: bounds.width, height: max(label.frame.height, 1))
            guard rect.intersects(row) else { continue }
            if label.isCurrent, case let band = row.insetBy(dx: 3, dy: 1), band.height > 1 {
                bandColor.setFill()
                UIBezierPath(roundedRect: band, cornerRadius: 4).fill()
            }
            let entryKey = label.number * 2 + (label.isCurrent ? 1 : 0)
            let entry = typesetCache[entryKey] ?? {
                let color = editor.resolvedAppearanceColor(theme.gutterColor(current: label.isCurrent)).cgColor
                let str = NSAttributedString(
                    string: String(label.number), attributes: [.font: theme.baseFont, .foregroundColor: color]
                )
                let line = CTLineCreateWithAttributedString(str)
                let val = (line, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
                typesetCache[entryKey] = val
                return val
            }()
            ctx.textPosition = CGPoint(x: bounds.width - 8 - entry.width, y: label.baseline - offY)
            CTLineDraw(entry.line, ctx)
        }
        ctx.restoreGState()
    }
}

extension IOSSourceEditorController {
    /// `ensuresLayout` lays out before reading, for tests. Drawing passes false.
    func lineNumberLabels(ensuresLayout: Bool = true) -> [IOSLineNumberLabel] {
        guard showsLineNumbers else { return [] }
        if ensuresLayout { textView.layoutIfNeeded() }
        return LineNumberGutterLayout.labels(
            for: IOSLineNumberLayout.visibleFragments(in: textView, ensuresLayout: ensuresLayout),
            lineIndex: lineIndex, selection: textView.selectedRange
        )
    }

    /// Reads `storage.mutableString` directly (O(edit), zero full-buffer String bridge).
    @objc func textStorageDidProcessEditing(_ notification: Notification) {
        let storage = textView.textStorage
        guard notification.object as AnyObject === storage,
              storage.editedMask.contains(.editedCharacters) else { return }
        let ed = storage.editedRange, prev = ed.length - storage.changeInLength, src = storage.mutableString
        guard ed.location != NSNotFound, prev >= 0, NSMaxRange(ed) <= src.length else {
            typedFenceOpener = TypedFenceOpener()
            lineIndex = IOSSourceLineIndex(utf16: src)
            return
        }
        let range = NSRange(ed.location, prev), replacement = src.substring(with: ed)
        if isReconciling { typedFenceOpener = TypedFenceOpener() } else {
            let edit = textView.fenceReplacement(in: range, with: replacement, changeInLength: storage.changeInLength)
            typedFenceOpener.trackReplacement(in: edit.range, with: edit.text, storage: src)
        }
        guard lineIndex.replaceCharacters(in: range, with: replacement), lineIndex.textUTF16Count == src.length
        else {
            lineIndex = IOSSourceLineIndex(utf16: src)
            return
        }
    }

    func applyLineNumberChrome() {
        needsLineNumberChrome = textView.markedTextRange != nil
        guard !needsLineNumberChrome else { return }
        let info = showsLineNumbers
            ? IOSLineNumberLayout.width(lineCount: lineIndex.lineCount, font: theme.baseFont, digits: gutterDigits)
            : nil
        if let info { gutterDigits = info.digits }
        isAdjustingSelection = true
        defer { isAdjustingSelection = false }
        textView.applyLineNumberGutter(width: info?.width ?? 0, background: resolvedAppearanceColor(theme.background))
    }
}
