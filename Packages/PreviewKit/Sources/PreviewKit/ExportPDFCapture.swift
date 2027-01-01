import CoreGraphics
import Foundation
@preconcurrency import WebKit

public enum ExportPDFCaptureError: Error, Equatable, Sendable {
    case invalidated, webContentProcessTerminated, geometryUnstable, emptyDocument
    case oversizeAtomicBox(heightPoints: CGFloat), oversizeCaptureArea(widthPoints: CGFloat, heightPoints: CGFloat)
    case breakCrossesPositionedContent(String), pageCountMismatch(planned: Int, captured: Int), captureFailed(String)
}

/// One PDF page that was scaled down in PDF space because its own width exceeded the
/// 14,400 pt user space.
public struct ExportPDFShrunkPage: Equatable, Sendable {
    public let pageNumber: Int, scale: CGFloat
    public init(pageNumber: Int, scale: CGFloat) {
        self.pageNumber = pageNumber
        self.scale = scale
    }
}

/// PDF bytes from one barrier-completed offscreen render.
public struct ExportPDFDocument: Equatable, Sendable {
    public let data: Data, pageCount: Int, plannedPageCount: Int, pageScales: [CGFloat], pageWidths: [CGFloat]
    public let maximumPageHeight: CGFloat, contentSize: CGSize, droppedTrailingBlankPages: Int, paintedBottom: CGFloat
    /// The smallest scale any output page received; 1 when nothing had to shrink.
    public var minimumScale: CGFloat {
        pageScales.min() ?? 1
    }

    /// The output pages (1-based) that were scaled down, in document order.
    public var shrunkPages: [ExportPDFShrunkPage] {
        pageScales.enumerated().compactMap { $1 < 1 ? ExportPDFShrunkPage(pageNumber: $0 + 1, scale: $1) : nil }
    }
}

/// The decoded span measurement: unsplittable spans, positioned offenders, overflow
/// width extents, and the post-settle baseline content width.
struct ExportSpanMeasurementResult: Sendable {
    let spans: [ExportPDFPagePlanner.Span], offenders: [ExportPositionedOffender]
    let wide: [ExportPDFPagePlanner.WidthExtent], baselineWidth: CGFloat, paintedBottom: CGFloat, bottomInset: CGFloat
}

/// A fixed/sticky/transformed/floated element inside the export DOM, with its document
/// bounds so the caller can test whether any planned break would cross it.
struct ExportPositionedOffender: Codable, Equatable, Sendable {
    let tag: String, className: String, minY: CGFloat, maxY: CGFloat
}

struct JoinedPDFDocument: Sendable { let data: Data, pageScales: [CGFloat], pageSizes: [CGSize] }

struct ExportPDFPieceCapture {
    typealias Capturer = @MainActor (WKPDFConfiguration, @escaping @MainActor (Result<Data, Error>) -> Void) -> Void
    /// One page is one WebKit call; a renderer that never answers must not hang the export.
    var timeoutNanoseconds: UInt64 = 60_000_000_000, capturer: Capturer?
    var pending: CancellableTimeoutWaiter<Result<Data, Error>>?
}

extension PreviewController {
    /// Export-only overflow expansion, then variable-height, per-page-width pagination
    /// (`docs/export-gates.md` D4). Everything happens at full size: no zoom and no
    /// width ceiling; a page whose own width exceeds 14,400 pt is scaled down in PDF
    /// space when joined, leaving the rest at 100%. `pageAspect` — the paper imageable
    /// `height / width` — bounds page height for Print as a soft budget; nil plans
    /// plain PDF pages.
    public func captureExportPDF(pageAspect: CGFloat? = nil) async throws -> ExportPDFDocument {
        try checkExportAlive()
        try await applyExportOverflowStyle()
        let geometry = try await settleExportGeometry()
        try checkExportAlive()
        let measured = try await measureUnsplittableSpans()
        let plan = try await runDetached {
            try Task.checkCancellation()
            let plan = try ExportPDFPagePlanner.plan(
                contentSize: geometry, baselineWidth: min(geometry.width, max(measured.baselineWidth, 1)),
                unsplittable: measured.spans, widthExtents: measured.wide, targetAspect: pageAspect,
                paintedBottom: measured.paintedBottom, bottomInset: measured.bottomInset
            )
            for page in plan.pages.dropLast() {
                if let hit = measured.offenders.first(where: {
                    $0.minY + 0.5 < page.rect.maxY && page.rect.maxY < $0.maxY - 0.5
                }) { throw ExportPDFCaptureError.breakCrossesPositionedContent("\(hit.tag).\(hit.className)") }
            }
            return plan
        }
        try checkExportAlive()
        try Task.checkCancellation()
        let pieces = try await captureExportPages(plan.pages.map(\.rect), inside: geometry)
        let scales = plan.pages.map(\.scale), customJoiner = exportPDFPageJoiner
        let joined = try await runDetached {
            try Task.checkCancellation()
            let out: JoinedPDFDocument
            if let customJoiner {
                let raw = try customJoiner(pieces, scales)
                try Task.checkCancellation()
                let sizes = try ExportPDFPageJoiner.pages(of: raw.data, empty: .emptyDocument)
                    .map { $0.getBoxRect(.mediaBox).size }
                out = JoinedPDFDocument(data: raw.data, pageScales: raw.pageScales, pageSizes: sizes)
            } else { out = try ExportPDFPageJoiner.joinWithSizes(pieces, scales: scales) }
            guard out.pageScales.count == scales.count else {
                throw ExportPDFCaptureError.pageCountMismatch(planned: scales.count, captured: out.pageScales.count)
            }
            return out
        }
        return ExportPDFDocument(
            data: joined.data, pageCount: joined.pageSizes.count, plannedPageCount: plan.pages.count,
            pageScales: joined.pageScales, pageWidths: joined.pageSizes.map(\.width),
            maximumPageHeight: joined.pageSizes.map(\.height).max() ?? 0, contentSize: geometry,
            droppedTrailingBlankPages: plan.droppedTrailingBlankPages, paintedBottom: measured.paintedBottom
        )
    }

    /// Guarded between every WebKit await so a mid-capture teardown fails typed rather
    /// than hanging on a dead renderer.
    func checkExportAlive() throws {
        guard !isInvalidated else { throw ExportPDFCaptureError.invalidated }
        guard !webContentProcessTerminated else { throw ExportPDFCaptureError.webContentProcessTerminated }
    }

    /// Injected once on the dedicated export controller so tables, code, display math,
    /// and Mermaid draw their overflow instead of scrolling inside the viewport, and so
    /// `#preview-root`'s `min-height: 100vh` cannot pin the root to a previous (taller)
    /// frame height while the settle loop shrinks the document. The live preview is a
    /// different controller and never receives this style.
    func applyExportOverflowStyle() async throws {
        _ = try await evaluateExportJS(Self.exportOverflowStyleJS, label: "export overflow style")
    }

    /// The unsplittable spans the planner complements into safe breaks: every atomic box
    /// (one span per element, its bounding rect) plus every line box (`Range.getClientRects`
    /// over non-whitespace text nodes, atomic subtrees rejected). Emitted as a flat
    /// [minY, maxY, …] number array in document coordinates to keep the JSON small.
    ///
    /// `baselineWidth` is the root border-box's right edge — the normal content width
    /// including padding — measured after the geometry settle, when the overflow style
    /// may already have grown the root past the export viewport. `wide` is a flat
    /// [minY, maxY, maxX, …] triple list of every measured element or line box whose
    /// right edge overflows the root's content box; the planner uses it to give each
    /// page the width of the widest content on that page (`maxX` re-adds the right
    /// padding so a page covers the padded overflow edge). Measured rects are first
    /// intersected with the padding box of every ancestor whose computed overflow-x
    /// clips (hidden, clip, auto, scroll) — text an `overflow: hidden` pill hides or
    /// ellipsizes must not mark the document wide — while elements the export style
    /// forces to `overflow: visible` (wide code, tables, math, Mermaid) still measure
    /// at their painted edge.
    ///
    /// Elements with computed position fixed/sticky, a non-none transform, or a float are
    /// returned as offenders: a break cannot be proven safe across one (the A1 design
    /// stop in `docs/export-gates.md`), so the caller fails typed when a planned break
    /// would land strictly inside one.
    func measureUnsplittableSpans() async throws -> ExportSpanMeasurementResult {
        let js = "window.PlainsongPreview && window.PlainsongPreview.measureExportPDFSpans"
            + " ? window.PlainsongPreview.measureExportPDFSpans() : null"
        guard let json = try await evaluateExportJS(js, label: "unsplittable spans") as? String else {
            throw ExportPDFCaptureError.geometryUnstable
        }
        return try await runDetached { try Self.decodeSpanMeasurement(Data(json.utf8)) }
    }

    /// WebKit's `createPDF` has no timeout and does not observe task cancellation. The wait
    /// here ends on whichever comes first; a late WebKit completion is then ignored.
    func captureExportPDFPiece(_ configuration: WKPDFConfiguration) async throws -> Data {
        @MainActor final class Ref { weak var waiter: CancellableTimeoutWaiter<Result<Data, Error>>? }
        let ref = Ref()
        let clear: @MainActor () -> Void = { [weak self] in
            if let cur = ref.waiter, self?.pdfPieceCapture.pending === cur { self?.pdfPieceCapture.pending = nil }
        }
        let res = await CancellableTimeoutWaiter<Result<Data, Error>>.run(
            timeout: pdfPieceCapture.timeoutNanoseconds,
            abort: { timedOut in // BUG-21
                clear()
                return .failure(timedOut ? ExportPDFCaptureError.captureFailed("timeout") : CancellationError())
            },
            start: { waiter in
                ref.waiter = waiter
                pdfPieceCapture.pending = waiter
                let finish: @MainActor (Result<Data, Error>) -> Void = {
                    clear()
                    waiter.resolve($0)
                }
                if let cap = pdfPieceCapture.capturer {
                    cap(configuration, finish)
                } else {
                    webView.createPDF(configuration: configuration) { out in Task { @MainActor in finish(out) } }
                }
            }
        )
        return try res.get()
    }

    /// `invalidate()` and a WebContent termination wake the page capture; the capture
    /// loop's `checkExportAlive()` then reports which one it was.
    func failPendingExportPDFPiece() {
        let pending = pdfPieceCapture.pending
        pdfPieceCapture.pending = nil
        pending?.resolve(.failure(CancellationError()))
    }

    /// Resizes the offscreen WebView to the settled full scroll size — no zoom, no width
    /// ceiling. The width includes the document's left/right padding.
    ///
    /// The caller's frame width is also a floor for the DOM's containing block. An
    /// offscreen WebView can report a narrower DOM than its native frame; flooring only
    /// the frame leaves prose narrow and makes a sub-floor measurement unable to
    /// converge. Enforce the floor in WebContent before measuring actual layout.
    func settleExportGeometry(timeoutNanoseconds: UInt64 = 10_000_000_000) async throws -> CGSize {
        struct Box: Codable { let width: Double, height: Double }
        let layout: @MainActor () -> Void = {
            #if os(macOS)
                self.webView.layoutSubtreeIfNeeded()
            #else
                self.webView.setNeedsLayout()
                self.webView.layoutIfNeeded()
            #endif
        }
        guard webView.bounds.width > 0, webView.bounds.height > 0 else { throw ExportPDFCaptureError.geometryUnstable }
        let layoutW = webView.bounds.width
        let widthJS = "(()=>{document.documentElement.style.setProperty('min-width','\(layoutW)px','important');"
            + "return true;})()"
        _ = try await evaluateExportJS(widthJS, label: "export layout width")
        layout()
        let start = DispatchTime.now().uptimeNanoseconds
        var previous: CGSize?
        while DispatchTime.now().uptimeNanoseconds &- start < timeoutNanoseconds {
            try checkExportAlive()
            try Task.checkCancellation()
            let raw = try await evaluateExportJS(Self.exportContentSizeJS, label: "export content size") as? String
            guard let json = raw, let box = try? JSONDecoder().decode(Box.self, from: Data(json.utf8)),
                  box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0
            else { throw ExportPDFCaptureError.geometryUnstable }
            let size = CGSize(width: box.width, height: box.height)
            let target = CGRect(x: 0, y: 0, width: max(size.width, layoutW), height: size.height)
            if webView.frame != target {
                webView.frame = target
                layout()
                continue
            }
            if let prev = previous, abs(prev.width - size.width) <= 0.5, abs(prev.height - size.height) <= 0.5,
               abs(webView.bounds.width - size.width) <= 0.5, abs(webView.bounds.height - size.height) <= 0.5
            { return size }
            previous = size
            try await Task.sleep(nanoseconds: 16_000_000)
        }
        throw ExportPDFCaptureError.geometryUnstable
    }

    private func runDetached<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let task = Task.detached(priority: .userInitiated, operation: work)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func captureExportPages(_ rects: [CGRect], inside contentSize: CGSize) async throws -> [Data] {
        // Pages wider than `maximumSide` capture `widePageSlack` of overscan
        // past the measured content edge, so the bounds guard allows that
        // much on every side.
        let slack = ExportPDFPagePlanner.widePageSlack + 0.5
        let bounds = CGRect(origin: .zero, size: contentSize).insetBy(dx: -slack, dy: -0.5)
        var pages: [Data] = []
        pages.reserveCapacity(rects.count)
        for (idx, rect) in rects.enumerated() {
            try checkExportAlive()
            try Task.checkCancellation()
            if let hook = exportPDFCaptureWillCaptureHook { try await hook(idx) }
            guard bounds.contains(rect) else { throw ExportPDFCaptureError.captureFailed("rect-outside-view") }
            let config = WKPDFConfiguration()
            config.rect = rect
            let piece: Data
            do { piece = try await captureExportPDFPiece(config) } catch {
                try checkExportAlive()
                try Task.checkCancellation()
                throw ExportPDFCaptureError.captureFailed(error.localizedDescription)
            }
            let count = (try? ExportPDFPageJoiner.pages(of: piece).count) ?? 0
            guard count == 1 else { throw ExportPDFCaptureError.pageCountMismatch(planned: 1, captured: count) }
            pages.append(piece)
        }
        guard !pages.isEmpty else { throw ExportPDFCaptureError.emptyDocument }
        return pages
    }

    private func evaluateExportJS(_ script: String, label: String) async throws -> Any? {
        try checkExportAlive()
        try Task.checkCancellation()
        do { return try await evaluateJavaScriptReply(script) } catch {
            try checkExportAlive()
            throw ExportPDFCaptureError.captureFailed("\(label): \(error.localizedDescription)")
        }
    }

    private nonisolated static func decodeSpanMeasurement(_ data: Data) throws -> ExportSpanMeasurementResult {
        struct Raw: Codable {
            let spans: [CGFloat], offenders: [ExportPositionedOffender], wide: [CGFloat]
            let baselineWidth: CGFloat, paintedBottom: CGFloat, bottomInset: CGFloat
        }
        try Task.checkCancellation()
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data),
              raw.spans.count % 2 == 0, raw.wide.count % 3 == 0,
              raw.baselineWidth.isFinite, raw.paintedBottom.isFinite, raw.bottomInset.isFinite
        else { throw ExportPDFCaptureError.geometryUnstable }
        var spans: [ExportPDFPagePlanner.Span] = [], wide: [ExportPDFPagePlanner.WidthExtent] = []
        for idx in stride(from: 0, to: raw.spans.count, by: 2) {
            let lo = raw.spans[idx], hi = raw.spans[idx + 1]
            if lo.isFinite, hi.isFinite, hi > lo { spans.append(.init(minY: lo, maxY: hi)) }
        }
        for idx in stride(from: 0, to: raw.wide.count, by: 3) {
            let lo = raw.wide[idx], hi = raw.wide[idx + 1], mx = raw.wide[idx + 2]
            if lo.isFinite, hi.isFinite, mx.isFinite, hi > lo,
               mx > 0 { wide.append(.init(minY: lo, maxY: hi, maxX: mx)) }
        }
        return .init(
            spans: spans, offenders: raw.offenders, wide: wide,
            baselineWidth: raw.baselineWidth, paintedBottom: raw.paintedBottom, bottomInset: raw.bottomInset
        )
    }

    private nonisolated static let exportOverflowStyleJS = """
    (()=>{const id="plainsong-export-layout";let s=document.getElementById(id)||\
    Object.assign(document.createElement("style"),{id});if(!s.parentNode)document.head.appendChild(s);s.textContent=`\
    #preview-root table,#preview-root pre,#preview-root pre code,#preview-root .plainsong-math-block,\
    #preview-root .plainsong-math-block>.katex-display,#preview-root .mermaid-rendered,\
    #preview-root .mermaid-rendered svg{overflow:visible!important;max-width:none!important}\
    #preview-root table,#preview-root pre,#preview-root pre code,\
    #preview-root .plainsong-math-block>.katex-display{width:max-content!important}\
    #preview-root pre,#preview-root pre code{white-space:pre!important}\
    #preview-root .plainsong-math-block>.katex-display{min-width:0!important}#preview-root{min-height:0!important}`;\
    return true;})()
    """

    private nonisolated static let exportContentSizeJS = """
    JSON.stringify((()=>{const r=document.getElementById("preview-root");let h=0;if(r){\
    const st=getComputedStyle(r),p=(parseFloat(st.paddingBottom)||0)+(parseFloat(st.borderBottomWidth)||0);let b=0;\
    for(const e of r.querySelectorAll("*"))b=Math.max(b,e.getBoundingClientRect().bottom);\
    h=b>0?b+scrollY+p:r.getBoundingClientRect().bottom+scrollY;}return{width:Math.max(\
    document.documentElement.scrollWidth,document.body.scrollWidth,document.documentElement.clientWidth,\
    document.body.clientWidth),height:Math.ceil(h)};})())
    """
}

/// Concatenates one-rect `pdf(configuration:)` captures into the single file Export as
/// PDF… writes. `scales[i]` is the PDF-space factor `ExportPDFPagePlanner.pageScale`
/// computed for the page `pieces[i]` captures: that piece's output media box is the
/// captured box scaled down, and the context scales its pages into it, so an
/// over-maximum width still fits the 14,400 pt default user space. Only the pages that
/// contain wide content shrink. Drawing through the CTM keeps text vector and
/// extractable. The returned `pageScales` holds one entry per output page — a piece can
/// legally contribute more than one PDF page — naming the scale each page was drawn at.
enum ExportPDFPageJoiner {
    static func pages(of data: Data, empty: ExportPDFCaptureError = .captureFailed("pdf-parse")) throws -> [CGPDFPage] {
        guard let doc = CGDataProvider(data: data as CFData).flatMap(CGPDFDocument.init), doc.numberOfPages > 0 else {
            throw empty
        }
        return try (1 ... doc.numberOfPages).map { num in
            guard let page = doc.page(at: num) else { throw ExportPDFCaptureError.captureFailed("pdf-page") }
            return page
        }
    }

    static func join(_ pieces: [Data], scales: [CGFloat]) throws -> (data: Data, pageScales: [CGFloat]) {
        let joined = try joinWithSizes(pieces, scales: scales)
        return (joined.data, joined.pageScales)
    }

    static func joinWithSizes(_ pieces: [Data], scales: [CGFloat]) throws -> JoinedPDFDocument {
        guard !pieces.isEmpty else { throw ExportPDFCaptureError.emptyDocument }
        guard pieces.count == scales.count, scales.allSatisfy({ $0 > 0 && $0.isFinite }) else {
            throw ExportPDFCaptureError.captureFailed("pdf-scale")
        }
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output) else {
            throw ExportPDFCaptureError.captureFailed("pdf-consumer")
        }
        var context: CGContext?, outScales: [CGFloat] = [], sizes: [CGSize] = []
        for (piece, scale) in zip(pieces, scales) {
            for page in try pages(of: piece) {
                var box = page.getBoxRect(.mediaBox).applying(.init(scaleX: scale, y: scale))
                if context == nil { context = CGContext(consumer: consumer, mediaBox: &box, nil) }
                guard let ctx = context else { throw ExportPDFCaptureError.captureFailed("pdf-context") }
                let boxData = NSData(bytes: &box, length: MemoryLayout<CGRect>.size)
                ctx.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                ctx.saveGState()
                if scale != 1 { ctx.scaleBy(x: scale, y: scale) }
                ctx.drawPDFPage(page)
                ctx.restoreGState()
                ctx.endPDFPage()
                outScales.append(scale)
                sizes.append(box.size)
            }
        }
        guard let ctx = context else { throw ExportPDFCaptureError.emptyDocument }
        ctx.closePDF()
        return .init(data: output as Data, pageScales: outScales, pageSizes: sizes)
    }
}
