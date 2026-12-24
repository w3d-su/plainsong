import AppKit
import STTextView

/// The picture that follows the pointer while selected text is dragged: that text, starting
/// exactly on top of itself.
///
/// It replaces STTextView's own. That one starts at the left edge of the text container and
/// the top of the paragraph but was placed at the start of the selection, so it appeared to
/// the right by the width of the text before it. In a wrapped paragraph it also showed the
/// lines above the selection, and lost the selection's last line: STTextView clears the rest
/// of that line from a position it looks up by the offset in the line, where TextKit expects
/// the offset in the paragraph.
@MainActor
enum EditorTextDragPicture {
    /// Shows the part of `ranges` that is on screen, so a drag of a whole long document does
    /// not need a picture as tall as the document.
    static func show(_ ranges: [NSTextRange], in textView: STTextView, on item: NSDraggingItem) {
        let layoutManager = textView.textLayoutManager
        // To draw its picture, STTextView laid out the whole selection. When that reaches above
        // the screen, TextKit moves the paragraphs there, away from where they are shown, until
        // the viewport is laid out again.
        layoutManager.textViewportLayoutController.layoutViewport()
        guard let viewport = layoutManager.textViewportLayoutController.viewportRange else { return }
        let ranges = ranges.compactMap { $0.intersection(viewport) }.filter { !$0.isEmpty }
        // STTextView lays its text out to the right of its own gutter.
        let textOrigin = CGPoint(x: textView.gutterView?.frame.width ?? 0, y: 0)
        let selection = selectionRects(of: ranges, textOrigin: textOrigin, in: textView)
        let frame = selection.reduce(CGRect.null) { $0.union($1) }
        guard !frame.isEmpty,
              let bitmap = textView.bitmapImageRepForCachingDisplay(in: frame),
              let context = NSGraphicsContext(bitmapImageRep: bitmap)?.cgContext
        else { return }

        // From the bitmap's bottom left corner to the text view's flipped coordinates.
        context.translateBy(x: -frame.minX, y: frame.maxY)
        context.scaleBy(x: 1, y: -1)
        context.clip(to: selection)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        textView.effectiveAppearance.performAsCurrentDrawingAppearance {
            for range in ranges {
                layoutManager.enumerateTextLayoutFragments(from: range.location) { fragment in
                    guard fragment.rangeInElement.location.compare(range.endLocation) == .orderedAscending else {
                        return false
                    }
                    let paragraph = fragment.layoutFragmentFrame.offsetBy(dx: textOrigin.x, dy: textOrigin.y)
                    let origin = textView.backingAlignedRect(paragraph, options: .alignAllEdgesNearest).origin
                    fragment.draw(at: origin, in: context)
                    return true
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()

        let picture = NSImage(size: frame.size)
        picture.addRepresentation(bitmap)
        item.setDraggingFrame(frame, contents: picture)
    }

    /// The highlighted part of each visible line, on whole pixels so the picture's pixels are
    /// the ones on screen.
    private static func selectionRects(
        of ranges: [NSTextRange],
        textOrigin: CGPoint,
        in textView: STTextView
    ) -> [CGRect] {
        let visibleRect = textView.visibleRect
        var rects: [CGRect] = []
        for range in ranges {
            textView.textLayoutManager.enumerateTextSegments(
                in: range,
                type: .selection,
                options: .rangeNotRequired
            ) { _, frame, _, _ in
                let rect = frame.offsetBy(dx: textOrigin.x, dy: textOrigin.y).intersection(visibleRect)
                if !rect.isEmpty {
                    rects.append(textView.backingAlignedRect(rect, options: .alignAllEdgesNearest))
                }
                return true
            }
        }
        return rects
    }
}
