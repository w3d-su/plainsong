import CoreGraphics
import Foundation

struct JoinedPDFDocument: Sendable {
    let data: Data
    let pageScales: [CGFloat]
    let pageSizes: [CGSize]
}

struct ExportPDFGapWindow: Equatable {
    let lo: CGFloat
    let hi: CGFloat
}

enum ExportPDFSpanMath {
    static func lowerBound<T>(_ items: [T], from start: Int = 0, where predicate: (T) -> Bool) -> Int {
        var lo = start, hi = items.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if predicate(items[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    static func mergeSpans(_ spans: [ExportPDFPagePlanner.Span], gap: CGFloat) -> [ExportPDFPagePlanner.Span] {
        var merged: [ExportPDFPagePlanner.Span] = []
        merged.reserveCapacity(spans.count)
        for span in spans.sorted(by: { $0.minY < $1.minY }) {
            if let last = merged.last, span.minY < last.maxY - gap {
                merged[merged.count - 1] = .init(minY: last.minY, maxY: max(last.maxY, span.maxY))
            } else {
                merged.append(span)
            }
        }
        return merged
    }

    static func intervalContaining(
        _ pos: CGFloat, in intervals: [ExportPDFPagePlanner.Span], eps: CGFloat
    ) -> ExportPDFPagePlanner.Span? {
        let idx = lowerBound(intervals) { $0.minY >= pos }
        guard idx > 0 else { return nil }
        let cand = intervals[idx - 1]
        return cand.minY + eps < pos && pos < cand.maxY - eps ? cand : nil
    }

    static func buildWindows(
        extents: [ExportPDFPagePlanner.WidthExtent],
        intervals: [ExportPDFPagePlanner.Span],
        threshold: CGFloat,
        end: CGFloat,
        eps: CGFloat
    ) -> [ExportPDFGapWindow] {
        let wideSpans = extents.filter { $0.maxX > threshold }.map {
            ExportPDFPagePlanner.Span(minY: $0.minY, maxY: $0.maxY)
        }
        let runs = mergeSpans(wideSpans, gap: -0.0001)
        let snapped = mergeSpans(runs.compactMap { run in
            let lo = max(0, intervalContaining(run.minY, in: intervals, eps: eps)?.minY ?? run.minY)
            let hi = min(end, intervalContaining(run.maxY, in: intervals, eps: eps)?.maxY ?? run.maxY)
            return hi > lo ? ExportPDFPagePlanner.Span(minY: lo, maxY: hi) : nil
        }, gap: eps)
        var windows: [ExportPDFGapWindow] = []
        for idx in snapped.indices {
            let run = snapped[idx]
            let prevMax = idx > 0 ? snapped[idx - 1].maxY : 0
            let nextMin = idx + 1 < snapped.count ? snapped[idx + 1].minY : end
            let beforeIdx = lowerBound(intervals) { $0.maxY > run.minY }
            let afterIdx = lowerBound(intervals) { $0.minY >= run.maxY }
            let topLo = max(prevMax, beforeIdx > 0 ? intervals[beforeIdx - 1].maxY : 0)
            let bottomHi = min(nextMin, afterIdx < intervals.count ? intervals[afterIdx].minY : end)
            for cand in [ExportPDFGapWindow(lo: topLo, hi: run.minY), ExportPDFGapWindow(lo: run.maxY, hi: bottomHi)]
                where cand.hi >= cand.lo && !windows.contains(cand)
            {
                windows.append(cand)
            }
        }
        return windows.sorted { $0.lo < $1.lo }
    }
}

enum ExportPDFPageJoiner {
    private struct Writer {
        let consumer: CGDataConsumer
        var context: CGContext?
        var pageScales: [CGFloat] = []
        var pageSizes: [CGSize] = []

        mutating func append(_ piece: Data, scale: CGFloat) throws {
            guard let provider = CGDataProvider(data: piece as CFData),
                  let document = CGPDFDocument(provider), document.numberOfPages > 0
            else { throw ExportPDFCaptureError.captureFailed("pdf-parse") }
            for num in 1 ... document.numberOfPages {
                guard let page = document.page(at: num) else { throw ExportPDFCaptureError.captureFailed("pdf-page") }
                let box = page.getBoxRect(.mediaBox)
                var mediaBox = CGRect(
                    x: box.origin.x * scale, y: box.origin.y * scale,
                    width: box.width * scale, height: box.height * scale
                )
                if context == nil { context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) }
                guard let ctx = context else { throw ExportPDFCaptureError.captureFailed("pdf-context") }
                var pageBox = mediaBox
                let boxData = NSData(bytes: &pageBox, length: MemoryLayout<CGRect>.size)
                ctx.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                ctx.saveGState()
                if scale != 1 { ctx.scaleBy(x: scale, y: scale) }
                ctx.drawPDFPage(page)
                ctx.restoreGState()
                ctx.endPDFPage()
                pageScales.append(scale)
                pageSizes.append(mediaBox.size)
            }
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
        var writer = Writer(consumer: consumer)
        for (piece, scale) in zip(pieces, scales) {
            try writer.append(piece, scale: scale)
        }
        guard let ctx = writer.context else { throw ExportPDFCaptureError.emptyDocument }
        ctx.closePDF()
        return JoinedPDFDocument(data: output as Data, pageScales: writer.pageScales, pageSizes: writer.pageSizes)
    }
}

enum ExportSpanMeasurementCodec {
    private struct Raw: Codable {
        let spans: [CGFloat]
        let offenders: [ExportPositionedOffender]
        let wide: [CGFloat]
        let baselineWidth: CGFloat
        let paintedBottom: CGFloat
        let bottomInset: CGFloat
    }

    static func decode(_ data: Data) throws -> ExportSpanMeasurementResult {
        try Task.checkCancellation()
        guard let raw = try? JSONDecoder().decode(Raw.self, from: data),
              raw.spans.count % 2 == 0, raw.wide.count % 3 == 0,
              raw.baselineWidth.isFinite, raw.paintedBottom.isFinite, raw.bottomInset.isFinite
        else { throw ExportPDFCaptureError.geometryUnstable }
        var spans: [ExportPDFPagePlanner.Span] = []
        spans.reserveCapacity(raw.spans.count / 2)
        for idx in stride(from: 0, to: raw.spans.count, by: 2) {
            let lo = raw.spans[idx], hi = raw.spans[idx + 1]
            if lo.isFinite, hi.isFinite, hi > lo { spans.append(.init(minY: lo, maxY: hi)) }
        }
        var wide: [ExportPDFPagePlanner.WidthExtent] = []
        wide.reserveCapacity(raw.wide.count / 3)
        for idx in stride(from: 0, to: raw.wide.count, by: 3) {
            let lo = raw.wide[idx], hi = raw.wide[idx + 1], mx = raw.wide[idx + 2]
            if lo.isFinite, hi.isFinite, mx.isFinite, hi > lo, mx > 0 {
                wide.append(.init(minY: lo, maxY: hi, maxX: mx))
            }
        }
        return ExportSpanMeasurementResult(
            spans: spans, offenders: raw.offenders, wide: wide,
            baselineWidth: raw.baselineWidth, paintedBottom: raw.paintedBottom, bottomInset: raw.bottomInset
        )
    }

    /// Calls bundled TypeScript `measureExportPDFSpans`; falls back to compact inline walker
    /// only for standalone test HTML pages without bundle.js.
    static let script = """
    window.PlainsongPreview && window.PlainsongPreview.measureExportPDFSpans
      ? window.PlainsongPreview.measureExportPDFSpans()
      : JSON.stringify((() => {
        const root = document.getElementById("preview-root");
        if (!root) return { spans: [], offenders: [], wide: [], baselineWidth: 0, paintedBottom: 0, bottomInset: 0 };
        const rr = root.getBoundingClientRect(), rs = getComputedStyle(root);
        const padR = parseFloat(rs.paddingRight) || 0;
        const bottomInset = (parseFloat(rs.paddingBottom) || 0) + (parseFloat(rs.borderBottomWidth) || 0);
        const baselineWidth = Math.ceil(rr.right + window.scrollX);
        const contentRight = rr.right + window.scrollX - padR;
        const sel = "img,svg,video,canvas,iframe,input,hr,tr,.katex,.katex-display,"
          + ".plainsong-math-block,.mermaid-rendered";
        const atomics = new Set(root.querySelectorAll(sel));
        const inA = (n) => {
          for (let e = n.nodeType === 1 ? n : n.parentElement; e && e !== root; e = e.parentElement)
            if (atomics.has(e)) return true;
          return false;
        };
        const spans = [], wide = [], clip = new Map();
        const clipR = (el) => {
          if (clip.has(el)) return clip.get(el);
          let lim = el === root ? Infinity : clipR(el.parentElement || root);
          if (getComputedStyle(el).overflowX !== "visible") {
            const b = el.getBoundingClientRect();
            lim = Math.min(lim, b.left + el.clientLeft + el.clientWidth + window.scrollX);
          }
          clip.set(el, lim); return lim;
        };
        const pushW = (r, c) => {
          if (r.height <= 0) return;
          const x = Math.min(r.right + window.scrollX, c);
          if (x > contentRight + 0.5) wide.push(r.top + window.scrollY, r.bottom + window.scrollY, x + padR);
        };
        const pushR = (r, c) => {
          if (r.height <= 0) return;
          const t = r.top + window.scrollY, b = r.bottom + window.scrollY;
          if (t !== spans[spans.length - 2] || b !== spans[spans.length - 1]) spans.push(t, b);
          pushW(r, c);
        };
        let paintedBottom = 0;
        for (const el of atomics) {
          const r = el.getBoundingClientRect();
          paintedBottom = Math.max(paintedBottom, r.bottom + window.scrollY);
          pushR(r, clipR(el.parentElement || root));
        }
        const acceptNode = (n) => (!n.textContent.trim() || inA(n) ? 2 : 1);
        const w = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, { acceptNode });
        const rng = document.createRange();
        for (let n = w.nextNode(); n; n = w.nextNode()) {
          rng.selectNodeContents(n);
          const c = clipR(n.parentElement || root);
          for (const r of rng.getClientRects()) pushR(r, c);
        }
        const offenders = [], st = [...root.children];
        while (st.length) {
          const el = st.pop(), r = el.getBoundingClientRect(), s = getComputedStyle(el);
          paintedBottom = Math.max(paintedBottom, r.bottom + window.scrollY);
          pushW(r, clipR(el.parentElement || root));
          const bad = s.position === "fixed" || s.position === "sticky"
            || (s.transform && s.transform !== "none") || s.float === "left" || s.float === "right";
          if (bad) {
            offenders.push({
              tag: el.tagName.toLowerCase(),
              className: typeof el.className === "string" ? el.className : "",
              minY: r.top + window.scrollY, maxY: r.bottom + window.scrollY
            });
          }
          if (!atomics.has(el)) for (let c = el.firstElementChild; c; c = c.nextElementSibling) st.push(c);
        }
        return { spans, offenders, wide, baselineWidth, paintedBottom, bottomInset };
      })())
    """
}
