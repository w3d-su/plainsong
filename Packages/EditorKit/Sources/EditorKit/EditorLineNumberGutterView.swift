import AppKit
import CoreGraphics
import STTextView

enum EditorLineNumberGutterFragments {
    @MainActor
    static func visible(
        in textView: STTextView, minY: CGFloat, maxY: CGFloat, limit: Int
    ) -> (fragments: [EditorLineNumberGutterLayout.Fragment], visited: Int) {
        let layoutManager = textView.textLayoutManager
        let contentManager = textView.textContentManager
        let documentRange = contentManager.documentRange
        if documentRange.isEmpty {
            var line: EditorLineNumberGutterLayout.Line?
            layoutManager.enumerateTextSegments(
                in: NSTextRange(location: documentRange.location), type: .standard, options: [.upstreamAffinity]
            ) { _, frame, baselinePosition, _ in
                let shift = paintedBaselineShift(
                    lineHeight: frame.height, paragraphStyle: textView.defaultParagraphStyle
                )
                line = EditorLineNumberGutterLayout.Line(frame: frame, baseline: frame.minY + baselinePosition + shift)
                return false
            }
            return (line.map { [.init(location: 0, firstLine: $0, bodyFrame: $0.frame)] } ?? [], 0)
        }
        guard let viewportRange = layoutManager.textViewportLayoutController.viewportRange else { return ([], 0) }
        var fragments: [EditorLineNumberGutterLayout.Fragment] = []
        var visited = 0
        layoutManager.enumerateTextLayoutFragments(from: viewportRange.location) { fragment in
            visited += 1
            guard visited <= limit,
                  fragment.rangeInElement.location.compare(viewportRange.endLocation) == .orderedAscending
            else { return false }
            let frame = fragment.layoutFragmentFrame
            if frame.minY > maxY { return false }
            guard frame.maxY >= minY, fragment.state == .layoutAvailable else { return true }
            let location = contentManager.offset(from: documentRange.location, to: fragment.rangeInElement.location)
            guard location != NSNotFound else { return true }
            fragments.append(self.fragment(
                fragment,
                at: location,
                defaultParagraphStyle: textView.defaultParagraphStyle
            ))
            return true
        }
        return (fragments, visited)
    }

    @MainActor
    static func fragment(
        _ fragment: NSTextLayoutFragment, at location: Int, defaultParagraphStyle: NSParagraphStyle?
    ) -> EditorLineNumberGutterLayout.Fragment {
        let origin = fragment.layoutFragmentFrame.origin
        var result = EditorLineNumberGutterLayout.Fragment(location: location)
        for lineFragment in fragment.textLineFragments {
            let bounds = lineFragment.typographicBounds
            let ownStyle = lineFragment.characterRange.length > 0
                ? lineFragment.attributedString.attribute(
                    .paragraphStyle,
                    at: 0,
                    effectiveRange: nil
                ) as? NSParagraphStyle
                : nil
            let shift = paintedBaselineShift(
                lineHeight: bounds.height,
                paragraphStyle: ownStyle ?? defaultParagraphStyle
            )
            let line = EditorLineNumberGutterLayout.Line(
                frame: bounds.offsetBy(dx: origin.x, dy: origin.y),
                baseline: origin.y + bounds.minY + lineFragment.glyphOrigin.y + shift
            )
            if lineFragment.isExtraLineFragment {
                result.extraLine = line
            } else {
                if result.firstLine == nil, !isCollapsedTableRow(lineFragment) { result.firstLine = line }
                result.bodyFrame = result.bodyFrame?.union(line.frame) ?? line.frame
            }
        }
        return result
    }

    nonisolated static func paintedBaselineShift(lineHeight: CGFloat, paragraphStyle: NSParagraphStyle?) -> CGFloat {
        let multiple = paragraphStyle?.lineHeightMultiple ?? 0
        return abs(multiple) > .ulpOfOne ? -(lineHeight * (multiple - 1) / 2) : 0
    }

    private static func isCollapsedTableRow(_ lineFragment: NSTextLineFragment) -> Bool {
        let attr = lineFragment.attributedString
        guard attr.length > 0 else { return false }
        let loc = min(lineFragment.characterRange.location, attr.length - 1)
        return attr.attribute(WYSIWYGTableRowPresentationMarker.collapsedRowAttribute, at: loc, effectiveRange: nil)
            as? Bool == true
    }
}

/// Viewport-only line-number gutter tiled beside `EditorScrollView`'s clip view.
@MainActor
final class EditorLineNumberGutterView: NSView {
    struct Style: Equatable {
        var font: NSFont
        var textColor: NSColor
        var currentLineTextColor: NSColor
        var backgroundColor: NSColor?

        init(font: NSFont, textColor: NSColor, currentLineTextColor: NSColor, backgroundColor: NSColor? = nil) {
            self.font = font; self.textColor = textColor
            self.currentLineTextColor = currentLineTextColor; self.backgroundColor = backgroundColor
        }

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

    nonisolated static let leadingInset: CGFloat = 4
    nonisolated static let trailingInset: CGFloat = 6
    static let fragmentVisitLimit = 1000
    private static let typesetNumberLimit = 1024

    private weak var textView: MarkdownSTTextView?
    private var observers: [NotificationToken] = []
    private(set) var style: Style
    private var digitWidth: CGFloat = 0
    private(set) var digits: Int?
    private(set) var thickness: CGFloat = 0
    private var needsThicknessUpdate = false
    private var typesetNumbers: [Int: (line: CTLine, width: CGFloat)] = [:]
    private var typesetAppearance: NSAppearance.Name?

    private(set) var lastDrawFragmentVisits = 0
    private(set) var drawCount = 0
    private(set) var lastDrawMilliseconds: Double = 0
    private(set) var totalDrawMilliseconds: Double = 0
    private(set) var thicknessChangeCount = 0
    private(set) var lastDrawnLabels: [EditorLineNumberGutterLayout.Label] = []

    init(textView: MarkdownSTTextView, scrollView: NSScrollView, style: Style) {
        self.textView = textView
        self.style = style
        super.init(frame: .zero)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        clipsToBounds = true
        digitWidth = Self.digitWidth(of: style.font)
        updateThickness(tile: false)
        observe(textView, scrollView: scrollView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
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

    func detach() {
        observers.removeAll()
        textView?.lineIndexCache.textDidChangeHandler = nil
        textView = nil
    }

    func textViewDidLayoutViewport() {
        needsDisplay = true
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
        guard let textView else { return }
        let dirtyRect = dirtyRect.intersection(bounds)
        guard !dirtyRect.isEmpty else { return }

        (style.backgroundColor ?? textView.backgroundColor ?? .textBackgroundColor).setFill()
        dirtyRect.fill()

        let top = convert(NSPoint(x: 0, y: dirtyRect.minY), to: textView).y
        let bottom = convert(NSPoint(x: 0, y: dirtyRect.maxY), to: textView).y
        let visible = EditorLineNumberGutterFragments.visible(
            in: textView, minY: min(top, bottom), maxY: max(top, bottom), limit: Self.fragmentVisitLimit
        )
        lastDrawFragmentVisits = visible.visited
        let selection = textView.selectedRange()
        let labels = EditorLineNumberGutterLayout.labels(
            for: visible.fragments, lineIndex: textView.lineIndexCache.currentIndex(), selection: selection
        )
        lastDrawnLabels = labels

        if textView.highlightSelectedLine, selection.length == 0 {
            drawCurrentLineBands(for: labels, in: textView)
        }
        if let context = NSGraphicsContext.current?.cgContext {
            drawNumbers(labels, in: textView, context: context)
        }
        NSColor.separatorColor.withAlphaComponent(0.1).setFill()
        NSRect(x: bounds.maxX - 1, y: dirtyRect.minY, width: 1, height: dirtyRect.height).fill()
    }

    private func drawCurrentLineBands(
        for labels: [EditorLineNumberGutterLayout.Label],
        in textView: MarkdownSTTextView
    ) {
        textView.selectedLineHighlightColor.setFill()
        for label in labels where label.isCurrent {
            let minY = convert(NSPoint(x: 0, y: label.frame.minY), from: textView).y
            let maxY = convert(NSPoint(x: 0, y: label.frame.maxY), from: textView).y
            backingAlignedRect(
                NSRect(x: bounds.minX, y: min(minY, maxY), width: bounds.width, height: abs(maxY - minY)),
                options: .alignAllEdgesNearest
            ).fill()
        }
    }

    private func drawNumbers(
        _ labels: [EditorLineNumberGutterLayout.Label], in textView: MarkdownSTTextView, context: CGContext
    ) {
        let appearance = effectiveAppearance.name
        if appearance != typesetAppearance || typesetNumbers.count > Self.typesetNumberLimit {
            typesetNumbers.removeAll()
            typesetAppearance = appearance
        }
        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for label in labels {
            let entry = typesetNumber(label.number, isCurrent: label.isCurrent)
            let baseline = convert(NSPoint(x: 0, y: label.baseline), from: textView).y
            context.textPosition = CGPoint(x: bounds.maxX - Self.trailingInset - entry.width, y: baseline)
            CTLineDraw(entry.line, context)
        }
        context.restoreGState()
    }

    private func typesetNumber(_ number: Int, isCurrent: Bool) -> (line: CTLine, width: CGFloat) {
        let key = number * 2 + (isCurrent ? 1 : 0)
        if let cached = typesetNumbers[key] { return cached }
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: String(number),
            attributes: [
                .font: style.font,
                .foregroundColor: (isCurrent ? style.currentLineTextColor : style.textColor).cgColor,
            ]
        ))
        let entry = (line, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
        typesetNumbers[key] = entry
        return entry
    }

    private func updateThickness(tile: Bool) {
        guard let textView else { return }
        guard !textView.hasMarkedText() else {
            needsThicknessUpdate = true
            return
        }
        needsThicknessUpdate = false
        let nextDigits = EditorLineNumberGutterDigits.next(
            forLineCount: textView.lineIndexCache.currentIndex().lineCount, current: digits
        )
        let newThickness = Self.thickness(digits: nextDigits, digitWidth: digitWidth)
        digits = nextDigits
        guard newThickness != thickness else { return }
        thickness = newThickness
        thicknessChangeCount += 1
        if tile { (superview as? NSScrollView)?.tile() }
    }

    private func observe(_ textView: MarkdownSTTextView, scrollView: NSScrollView) {
        let center = NotificationCenter.default
        observers.append(NotificationToken(center.addObserver(
            forName: STTextView.didChangeSelectionNotification, object: textView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.needsThicknessUpdate { self.updateThickness(tile: true) }
                self.needsDisplay = true
            }
        }))
        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        observers.append(NotificationToken(center.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clipView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.needsDisplay = true }
        }))
        textView.lineIndexCache.textDidChangeHandler = { [weak self] in
            self?.updateThickness(tile: true)
            self?.needsDisplay = true
        }
    }

    private static func digitWidth(of font: NSFont) -> CGFloat {
        "0123456789".map { (String($0) as NSString).size(withAttributes: [.font: font]).width }.max() ?? font.pointSize
    }
}
