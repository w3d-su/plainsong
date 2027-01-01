import AppKit
import CoreGraphics
import STTextView

/// Reads the laid-out TextKit fragments that a gutter rect shows.
enum EditorLineNumberGutterFragments {
    typealias GutterLayout = EditorLineNumberGutterLayout

    /// Fragments intersecting `minY...maxY` (text view coordinates), visiting only the
    /// TextKit viewport: past its end TextKit would create elements the cache trimmer
    /// has released. Fragments without layout are skipped; their layout redraws the gutter.
    @MainActor
    static func visible(
        in textView: STTextView, minY: CGFloat, maxY: CGFloat, limit: Int
    ) -> (fragments: [GutterLayout.Fragment], visited: Int) {
        let lm = textView.textLayoutManager, cm = textView.textContentManager, doc = cm.documentRange
        if doc.isEmpty {
            var line: GutterLayout.Line?
            let range = NSTextRange(location: doc.location)
            lm.enumerateTextSegments(in: range, type: .standard, options: [.upstreamAffinity]) { _, frame, base, _ in
                let shift = paintedBaselineShift(
                    lineHeight: frame.height,
                    paragraphStyle: textView.defaultParagraphStyle
                )
                line = .init(frame: frame, baseline: frame.minY + base + shift)
                return false
            }
            return (line.map { [.init(location: 0, firstLine: $0, bodyFrame: $0.frame)] } ?? [], 0)
        }
        guard let vp = lm.textViewportLayoutController.viewportRange else { return ([], 0) }
        var fragments: [GutterLayout.Fragment] = [], visited = 0
        lm.enumerateTextLayoutFragments(from: vp.location) { frag in
            visited += 1
            guard visited <= limit,
                  frag.rangeInElement.location.compare(vp.endLocation) == .orderedAscending else { return false }
            let frame = frag.layoutFragmentFrame
            if frame.minY > maxY { return false }
            guard frame.maxY >= minY, frag.state == .layoutAvailable else { return true }
            let loc = cm.offset(from: doc.location, to: frag.rangeInElement.location)
            if loc != NSNotFound {
                fragments.append(makeFragment(frag, at: loc, defaultStyle: textView.defaultParagraphStyle))
            }
            return true
        }
        return (fragments, visited)
    }

    @MainActor
    private static func makeFragment(
        _ frag: NSTextLayoutFragment, at location: Int, defaultStyle: NSParagraphStyle?
    ) -> GutterLayout.Fragment {
        let org = frag.layoutFragmentFrame.origin, colAttr = WYSIWYGTableRowPresentationMarker.collapsedRowAttribute
        var res = GutterLayout.Fragment(location: location)
        for lineFrag in frag.textLineFragments {
            let bounds = lineFrag.typographicBounds, attr = lineFrag.attributedString
            let own = lineFrag.characterRange.length > 0
                ? attr.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle : nil
            let shift = paintedBaselineShift(lineHeight: bounds.height, paragraphStyle: own ?? defaultStyle)
            let line = GutterLayout.Line(
                frame: bounds.offsetBy(dx: org.x, dy: org.y),
                baseline: org.y + bounds.minY + lineFrag.glyphOrigin.y + shift
            )
            if lineFrag.isExtraLineFragment {
                res.extraLine = line
            } else {
                let idx = min(lineFrag.characterRange.location, max(attr.length - 1, 0))
                let collapsed = attr.length > 0
                    && (attr.attribute(colAttr, at: idx, effectiveRange: nil) as? Bool) == true
                if res.firstLine == nil, !collapsed { res.firstLine = line }
                res.bodyFrame = res.bodyFrame?.union(line.frame) ?? line.frame
            }
        }
        return res
    }

    nonisolated static func paintedBaselineShift(lineHeight: CGFloat, paragraphStyle: NSParagraphStyle?) -> CGFloat {
        let mult = paragraphStyle?.lineHeightMultiple ?? 0
        return abs(mult) > .ulpOfOne ? -(lineHeight * (mult - 1) / 2) : 0
    }
}

/// Viewport-only line-number gutter tiled beside `EditorScrollView`'s clip view.
@MainActor
final class EditorLineNumberGutterView: NSView {
    struct Style: Equatable {
        var font: NSFont, textColor, currentLineTextColor: NSColor, backgroundColor: NSColor?
        init(font: NSFont, textColor: NSColor, currentLineTextColor: NSColor, backgroundColor: NSColor? = nil) {
            self.font = font
            self.textColor = textColor
            self.currentLineTextColor = currentLineTextColor
            self.backgroundColor = backgroundColor
        }

        /// The editor's gutter for these settings, or `nil` when line numbers are off.
        init?(showing showsLineNumbers: Bool, theme: MarkdownEditorTheme, font: NSFont) {
            self.init(showing: showsLineNumbers, syntaxTheme: .builtIn(theme), font: font)
        }

        init?(showing showsLineNumbers: Bool, syntaxTheme: MarkdownSyntaxTheme, font: NSFont) {
            guard showsLineNumbers else { return nil }
            self.init(
                font: font, textColor: syntaxTheme.mutedColor,
                currentLineTextColor: syntaxTheme.textColor, backgroundColor: syntaxTheme.gutterBackgroundColor
            )
        }
    }

    nonisolated static let leadingInset: CGFloat = 4, trailingInset: CGFloat = 6
    /// Draws visit at most this many fragments, so a dirty rect TextKit has not laid out
    /// yet still costs a bounded amount.
    static let fragmentVisitLimit = 1000
    private static let typesetNumberLimit = 1024

    private weak var textView: MarkdownSTTextView?
    private var observers: [NotificationToken] = [], digitWidth: CGFloat = 0, needsThicknessUpdate = false
    private var typesetNumbers: [Int: (line: CTLine, width: CGFloat)] = [:], typesetAppearance: NSAppearance.Name?
    private(set) var style: Style
    private(set) var digits: Int?, thickness: CGFloat = 0
    /// Diagnostics for tests and probes.
    private(set) var lastDrawFragmentVisits = 0, drawCount = 0, thicknessChangeCount = 0
    private(set) var lastDrawMilliseconds: Double = 0, totalDrawMilliseconds: Double = 0
    private(set) var lastDrawnLabels: [EditorLineNumberGutterLayout.Label] = []

    init(textView: MarkdownSTTextView, scrollView: NSScrollView, style: Style) {
        self.textView = textView
        self.style = style
        super.init(frame: .zero)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        clipsToBounds = true
        digitWidth = Self.digitWidth(of: style.font)
        updateThickness(tile: false)
        let nc = NotificationCenter.default, clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        func watch(_ name: Notification.Name, _ obj: AnyObject,
                   _ body: @escaping @MainActor () -> Void) -> NotificationToken
        {
            NotificationToken(nc.addObserver(forName: name, object: obj, queue: .main) { _ in
                MainActor.assumeIsolated(body)
            })
        }
        observers = [
            watch(STTextView.didChangeSelectionNotification, textView) { [weak self] in
                guard let self else { return }
                if needsThicknessUpdate { updateThickness(tile: true) }
                needsDisplay = true
            },
            watch(NSView.boundsDidChangeNotification, clip) { [weak self] in self?.needsDisplay = true },
        ]
        textView.lineIndexCache.textDidChangeHandler = { [weak self] in
            self?.updateThickness(tile: true)
            self?.needsDisplay = true
        }
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool {
        true
    }

    override var isOpaque: Bool {
        false
    }

    override func isAccessibilityElement() -> Bool {
        false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    /// TextKit laid out the viewport: fragment frames may have moved.
    func textViewDidLayoutViewport() {
        needsDisplay = true
    }

    func update(style newStyle: Style) {
        guard newStyle != style else { return }
        let fontChanged = newStyle.font != style.font
        style = newStyle
        typesetNumbers.removeAll()
        if fontChanged {
            digitWidth = Self.digitWidth(of: newStyle.font)
            digits = nil
            updateThickness(tile: true)
        }
        needsDisplay = true
    }

    /// Removes observers; the owner removes the view from the scroll view.
    func detach() {
        observers.removeAll()
        textView?.lineIndexCache.textDidChangeHandler = nil
        textView = nil
    }

    nonisolated static func thickness(digits: Int, digitWidth: CGFloat) -> CGFloat {
        ceil(leadingInset + CGFloat(digits) * digitWidth + trailingInset)
    }

    override func draw(_ dirtyRect: NSRect) {
        drawCount += 1
        let start = DispatchTime.now().uptimeNanoseconds
        defer {
            lastDrawMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            totalDrawMilliseconds += lastDrawMilliseconds
        }
        let dirty = dirtyRect.intersection(bounds)
        guard let textView, !dirty.isEmpty else { return }
        (style.backgroundColor ?? textView.backgroundColor ?? .textBackgroundColor).setFill()
        dirty.fill()
        let top = convert(NSPoint(x: 0, y: dirty.minY), to: textView).y
        let bot = convert(NSPoint(x: 0, y: dirty.maxY), to: textView).y
        let vis = EditorLineNumberGutterFragments.visible(
            in: textView,
            minY: min(top, bot),
            maxY: max(top, bot),
            limit: Self.fragmentVisitLimit
        )
        lastDrawFragmentVisits = vis.visited
        let sel = textView.selectedRange(),
            idx = textView.lineIndexCache.currentIndex()
        let labels = EditorLineNumberGutterLayout.labels(for: vis.fragments, lineIndex: idx, selection: sel)
        lastDrawnLabels = labels
        if textView.highlightSelectedLine, sel.length == 0 {
            textView.selectedLineHighlightColor.setFill()
            for lbl in labels where lbl.isCurrent {
                let lo = convert(NSPoint(x: 0, y: lbl.frame.minY), from: textView).y
                let hi = convert(NSPoint(x: 0, y: lbl.frame.maxY), from: textView).y
                let band = NSRect(x: bounds.minX, y: min(lo, hi), width: bounds.width, height: abs(hi - lo))
                backingAlignedRect(band, options: .alignAllEdgesNearest).fill()
            }
        }
        if let ctx = NSGraphicsContext.current?.cgContext { drawNumbers(labels, in: textView, context: ctx) }
        NSColor.separatorColor.withAlphaComponent(0.1).setFill()
        NSRect(x: bounds.maxX - 1, y: dirty.minY, width: 1, height: dirty.height).fill()
    }

    private func drawNumbers(
        _ labels: [EditorLineNumberGutterLayout.Label], in textView: MarkdownSTTextView, context: CGContext
    ) {
        let app = effectiveAppearance.name
        if app != typesetAppearance || typesetNumbers.count > Self.typesetNumberLimit {
            typesetNumbers.removeAll()
            typesetAppearance = app
        }
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for lbl in labels {
            let key = lbl.number * 2 + (lbl.isCurrent ? 1 : 0)
            let entry = typesetNumbers[key] ?? {
                let color = (lbl.isCurrent ? style.currentLineTextColor : style.textColor).cgColor
                let attrs: [NSAttributedString.Key: Any] = [.font: style.font, .foregroundColor: color]
                let line = CTLineCreateWithAttributedString(NSAttributedString(
                    string: "\(lbl.number)",
                    attributes: attrs
                ))
                let val = (line, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
                typesetNumbers[key] = val
                return val
            }()
            let yPos = convert(NSPoint(x: 0, y: lbl.baseline), from: textView).y
            context.textPosition = CGPoint(x: bounds.maxX - Self.trailingInset - entry.width, y: yPos)
            CTLineDraw(entry.line, context)
        }
        context.restoreGState()
    }

    /// O(1) on the shared index while typing; a change of width retiles the scroll view,
    /// which re-wraps the text, so it waits for marked text to be committed.
    private func updateThickness(tile: Bool) {
        guard let textView else { return }
        guard !textView.hasMarkedText() else {
            needsThicknessUpdate = true
            return
        }
        needsThicknessUpdate = false
        let lineCount = textView.lineIndexCache.currentIndex().lineCount
        let next = EditorLineNumberGutterDigits.next(forLineCount: lineCount, current: digits)
        let nextW = Self.thickness(digits: next, digitWidth: digitWidth)
        digits = next
        guard nextW != thickness else { return }
        thickness = nextW
        thicknessChangeCount += 1
        if tile { (superview as? NSScrollView)?.tile() }
    }

    private static func digitWidth(of font: NSFont) -> CGFloat {
        "0123456789".map { (String($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? font.pointSize
    }
}
