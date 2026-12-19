import CoreGraphics
import Foundation

/// Variable-height, per-page-width page plan for Export as PDF… and Print…
/// (`docs/export-gates.md` D4, A1 + the 2026-10-08/09 owner decisions).
///
/// The caller measures **unsplittable spans** — every line box (Range.getClientRects over
/// non-whitespace text nodes) and every atomic box (images, SVG, media, controls, rules,
/// table rows, KaTeX, Mermaid) — in document coordinates. Padding, borders and
/// backgrounds are not spans; `paintedBottom` covers painted content after the last
/// span. A **safe break** is any
/// vertical position not strictly inside an unsplittable span. Gaps between top-level
/// blocks, between li/tr/blockquote/MDX-card children, and between the line boxes of
/// paragraphs and pre blocks all fall out of that complement automatically; no container
/// classification is needed.
public enum ExportPDFPagePlanner {
    public static let maximumSide: CGFloat = 14400

    /// The largest raster area a `WKWebView.pdf` capture may ask WebKit to paint, in
    /// CSS px². Measured 2026-10-09 (probe, `docs/perf-log.md`): captures succeed at
    /// 1,064,098,819 px and terminate the WebContent process at 1,088,802,597 px —
    /// the true limit sits near 2³⁰ px (1,073,741,824), independent of aspect ratio
    /// and device pixel ratio. The budget stays at half of it (2²⁹) so the same
    /// guarantee holds on machines and OS versions whose limit is lower; it only
    /// lowers the height budget of pages wider than ~37,300 pt.
    public static let captureAreaBudget: CGFloat = 536_870_912

    /// The fraction of the baseline width a printed page's content may occupy before it
    /// is isolated as a wide run: past `baseline / printWideFraction` (≈ 1.11 ×
    /// baseline) the page would print more than 10% smaller than a normal page under
    /// `.pageScaleToFit`. PDF uses the absolute `maximumSide` threshold instead, since
    /// pages up to 14,400 pt stay at 100% (2026-10-09 owner decision).
    public static let printWideFraction: CGFloat = 0.9

    /// Extra capture width appended only to pages wider than `maximumSide`: WebKit
    /// can paint the tail of a very long line past the right edge the geometry
    /// measurement reports, so a capture rect cut at the measured edge clips the
    /// last glyphs.
    /// Calibrated 2026-10-10 (`docs/perf-log.md`): the minimum capture overscan that
    /// restores a line-end sentinel was ≈0 pt at ~101k pt content width, ~10 pt at
    /// ~130k, ~68 pt at ~812k, ~98 pt at ~1.95M and ~5–66 pt at ~3.35M — bounded and
    /// non-monotonic (a glyph-boundary effect, not proportional to width), so the
    /// slack is a constant twice the worst observed need (~100 pt). It applies only
    /// after run classification — it can never promote a page into a run — and only
    /// past `maximumSide`, where every page already has to shrink; adding it to a
    /// narrower page would lower its print scale for no benefit (E1 forbids that).
    /// A 1-glyph loss was measured at 130k pt with slack 0.
    public static let widePageSlack: CGFloat = 200

    /// One unsplittable vertical interval in full-size layout coordinates.
    public struct Span: Equatable, Sendable {
        public let minY: CGFloat
        public let maxY: CGFloat

        public init(minY: CGFloat, maxY: CGFloat) {
            self.minY = minY
            self.maxY = maxY
        }

        public var height: CGFloat {
            maxY - minY
        }
    }

    /// The rightmost edge (`maxX`, right padding included) of content occupying one
    /// vertical interval. The measurement layer emits one only for content wider than
    /// the baseline, so this list stays small.
    public struct WidthExtent: Equatable, Sendable {
        public let minY: CGFloat
        public let maxY: CGFloat
        public let maxX: CGFloat

        public init(minY: CGFloat, maxY: CGFloat, maxX: CGFloat) {
            self.minY = minY
            self.maxY = maxY
            self.maxX = maxX
        }
    }

    /// One output page: its full-size capture rect in document coordinates (always
    /// `x: 0`) and the PDF-space scale the joiner applies to it (≤ 1).
    public struct Page: Equatable, Sendable {
        public let rect: CGRect
        public let scale: CGFloat

        public init(rect: CGRect, scale: CGFloat) {
            self.rect = rect
            self.scale = scale
        }
    }

    /// The capture plan: ordered full-size page rects, each with its own width and
    /// PDF-space scale.
    public struct Plan: Equatable, Sendable {
        public let pages: [Page]

        /// Without a painted end, trailing pages dropped by the span-intersection
        /// safety net. With one, `ceil((contentHeight - E - bottomInset) / softBudget)`
        /// when the excess is greater than 1 pt, where E is the painted end.
        public let droppedTrailingBlankPages: Int

        public init(pages: [Page], droppedTrailingBlankPages: Int = 0) {
            self.pages = pages
            self.droppedTrailingBlankPages = droppedTrailingBlankPages
        }
    }

    /// 1 while a page's own width fits the 14,400 pt default user space; otherwise the
    /// factor that brings that page's width down to the maximum.
    public static func pageScale(width: CGFloat) -> CGFloat {
        guard width > maximumSide, width.isFinite else { return 1 }
        return maximumSide / width
    }

    /// Splits the painted document end into safe pages, giving each page the width its
    /// own content requires.
    ///
    /// `baselineWidth` is the document's normal content width including padding (the
    /// `#preview-root` border edge measured after the geometry settle); it is clamped
    /// into [1, contentSize.width]. `widthExtents` carries the overflow right edges.
    /// `targetAspect` — the paper imageable `height / width` — bounds a page to
    /// `width × aspect` for Print as a *soft* budget; nil plans PDF pages bounded only
    /// by the hard 14,400 pt user-space cap. A non-finite aspect or one ≤ 0.01 (below
    /// any real paper) is treated as nil.
    public static func plan(
        contentSize: CGSize,
        baselineWidth: CGFloat,
        unsplittable: [Span],
        widthExtents: [WidthExtent],
        targetAspect: CGFloat? = nil,
        paintedBottom: CGFloat? = nil,
        bottomInset: CGFloat = 0
    ) throws(ExportPDFCaptureError) -> Plan {
        guard contentSize.width.isFinite, contentSize.height.isFinite,
              contentSize.width > 0, contentSize.height > 0
        else { throw .emptyDocument }
        let baseline = min(contentSize.width, max(baselineWidth.isFinite ? baselineWidth : 1, 1))
        let layout = Layout(
            baseline: baseline, contentWidth: contentSize.width,
            aspect: targetAspect.flatMap { $0.isFinite && $0 > 0.01 ? $0 : nil },
            spans: unsplittable, extents: widthExtents
        )
        return try layout.plan(height: contentSize.height, paintedBottom: paintedBottom, bottomInset: bottomInset)
    }

    static func captureWidth(for width: CGFloat, contentWidth: CGFloat) -> CGFloat {
        guard width > maximumSide else { return width }
        return min(width + widePageSlack, contentWidth + widePageSlack)
    }
}
