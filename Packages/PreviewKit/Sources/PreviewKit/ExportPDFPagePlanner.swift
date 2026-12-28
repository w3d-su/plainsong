import CoreGraphics
import Foundation

private typealias Planner = ExportPDFPagePlanner

/// O(N log N) variable-height, per-page-width PDF and Print page planner (`docs/export-gates.md` D4).
public enum ExportPDFPagePlanner {
    public static let maximumSide: CGFloat = 14400, captureAreaBudget: CGFloat = 536_870_912
    public static let printWideFraction: CGFloat = 0.9, widePageSlack: CGFloat = 200

    public struct Span: Equatable, Sendable {
        public let minY: CGFloat, maxY: CGFloat
        public var height: CGFloat {
            maxY - minY
        }

        public init(minY: CGFloat, maxY: CGFloat) {
            self.minY = minY; self.maxY = maxY
        }
    }

    public struct WidthExtent: Equatable, Sendable {
        public let minY: CGFloat, maxY: CGFloat, maxX: CGFloat
        public init(minY: CGFloat, maxY: CGFloat, maxX: CGFloat) {
            self.minY = minY; self.maxY = maxY; self.maxX = maxX
        }
    }

    public struct Page: Equatable, Sendable {
        public let rect: CGRect, scale: CGFloat
        public init(rect: CGRect, scale: CGFloat) {
            self.rect = rect; self.scale = scale
        }
    }

    public struct Plan: Equatable, Sendable {
        public let pages: [Page], droppedTrailingBlankPages: Int
        public init(pages: [Page], droppedTrailingBlankPages: Int = 0) {
            self.pages = pages; self.droppedTrailingBlankPages = droppedTrailingBlankPages
        }
    }

    public static func pageScale(width: CGFloat) -> CGFloat {
        width > maximumSide && width.isFinite ? maximumSide / width : 1
    }

    static func captureWidth(for width: CGFloat, contentWidth: CGFloat) -> CGFloat {
        width > maximumSide ? min(width + widePageSlack, contentWidth + widePageSlack) : width
    }

    public static func plan(
        contentSize: CGSize, baselineWidth: CGFloat, unsplittable: [Span], widthExtents: [WidthExtent],
        targetAspect: CGFloat? = nil, paintedBottom: CGFloat? = nil, bottomInset: CGFloat = 0
    ) throws(ExportPDFCaptureError) -> Plan {
        try PDFPagePlannerCore(
            contentSize: contentSize, baselineWidth: baselineWidth, unsplittable: unsplittable,
            widthExtents: widthExtents, targetAspect: targetAspect, paintedBottom: paintedBottom
        ).build(bottomInset: bottomInset)
    }
}

private struct PDFPagePlannerCore {
    typealias Span = Planner.Span
    let eps: CGFloat = 0.5, cWidth: CGFloat, cHeight: CGFloat, baseline: CGFloat
    let aspect: CGFloat?, lastMax: CGFloat, pEnd: CGFloat?, end: CGFloat, maxExtH: CGFloat
    let spans: [Span], extents: [Planner.WidthExtent], windows: [Span]

    init(
        contentSize: CGSize, baselineWidth: CGFloat, unsplittable: [Span],
        widthExtents: [Planner.WidthExtent], targetAspect: CGFloat?, paintedBottom: CGFloat?
    ) throws(ExportPDFCaptureError) {
        let width = contentSize.width, height = contentSize.height
        guard width > 0, height > 0, width.isFinite, height.isFinite else { throw .emptyDocument }
        let base = min(width, max(baselineWidth.isFinite ? baselineWidth : 1, 1))
        let asp = targetAspect.flatMap { $0.isFinite && $0 > 0.01 ? $0 : nil }
        let merged = Self.mergeSpans(unsplittable.filter { $0.maxY > $0.minY }, gap: 0.5), last = merged.last?.maxY ?? 0
        let painted = paintedBottom.map { min(height, max($0.isFinite ? $0 : 0, last)) }.flatMap { $0 > 0.5 ? $0 : nil }
        let finalEnd = painted ?? height; guard finalEnd > 0 else { throw .emptyDocument }
        let filtered = widthExtents.filter { $0.maxY > $0.minY && $0.maxX > base }.sorted { $0.minY < $1.minY }
        cWidth = width; cHeight = height; baseline = base; aspect = asp; spans = merged; lastMax = last
        pEnd = painted; end = finalEnd; extents = filtered; maxExtH = filtered.reduce(0) { max($0, $1.maxY - $1.minY) }
        let thresh = asp == nil ? Planner.maximumSide : base / Planner.printWideFraction
        windows = Self.buildWindows(filtered, spans: merged, thresh: thresh, end: finalEnd)
    }

    func build(bottomInset: CGFloat) throws(ExportPDFCaptureError) -> Planner.Plan {
        let cap = pEnd == nil ? end : (spans.last?.maxY ?? end)
        var pages: [Planner.Page] = [], top: CGFloat = 0
        while top < cap - eps {
            let winIdx = Self.lowerBound(windows) { $0.minY > top + eps }
            let limit = min(cap, winIdx < windows.count ? windows[winIdx].maxY : end)
            if limit > top + eps, limit < cap - eps, !spans.isEmpty, !hasOverlap(top, limit) { top = limit; continue }
            let page = try pageFromTop(top, limit: limit)
            guard page.rect.maxY > top + eps else { throw .emptyDocument }
            let next = Self.lowerBound(spans) { $0.minY >= page.rect.maxY - eps }
            if !hasOverlap(page.rect.minY, page.rect.maxY), next < spans.count { top = spans[next].minY; continue }
            pages.append(page); top = page.rect.maxY
        }
        if let pEnd, let last = spans.last, pEnd > lastMax + eps { appendTail(&pages, last: last, pEnd: pEnd) }
        var dropped = 0
        if let pEnd {
            let excess = cHeight - pEnd - max(0, bottomInset.isFinite ? bottomInset : 0)
            dropped = excess > 1 ? Int(ceil(excess / budget(baseline, soft: true))) : 0
        } else {
            while pages.count > 1, !spans.isEmpty, let last = pages.last, !hasOverlap(last.rect.minY, last.rect.maxY) {
                pages.removeLast(); dropped += 1
            }
        }
        return Planner.Plan(pages: pages, droppedTrailingBlankPages: dropped)
    }

    private func pageFromTop(_ top: CGFloat, limit: CGFloat) throws(ExportPDFCaptureError) -> Planner.Page {
        var width = baseline
        while true {
            let cw = Planner.captureWidth(for: width, contentWidth: cWidth)
            let first = try initialSlice(top: top, limit: limit, capture: cw)
            var slice = applyGapOwnership(first, limit: limit, capture: cw)
            let measured = pageWidth(slice.minY, slice.maxY); if measured > width { width = measured; continue }
            slice = try enforceFinalHardBudget(slice, capture: cw); return makePage(slice.minY, slice.maxY)
        }
    }

    private func initialSlice(top: CGFloat, limit: CGFloat, capture: CGFloat) throws(ExportPDFCaptureError) -> Span {
        let target = top + budget(capture, soft: true)
        guard target < limit - eps else { return Span(minY: top, maxY: limit) }
        if let hit = Self.intervalContaining(target, in: spans, eps: eps) {
            if hit.minY > top + eps, hasOverlap(top, hit.minY) { return Span(minY: top, maxY: hit.minY) }
            return try extensionSlice(hit, from: top, limit: limit)
        }
        let slice = Span(minY: top, maxY: target), idx = Self.lowerBound(spans) { $0.maxY > target + eps }
        if !hasOverlap(slice.minY, slice.maxY), idx < spans.count, spans[idx].minY < limit - eps {
            return try extensionSlice(spans[idx], from: top, limit: limit)
        }
        return slice
    }

    private func extensionSlice(_ item: Span, from top: CGFloat, limit: CGFloat) throws(ExportPDFCaptureError) -> Span {
        let boxCW = spanCapture(item.minY, item.maxY), boxHard = budget(boxCW)
        if item.height > Planner.maximumSide { throw .oversizeAtomicBox(heightPoints: item.height) }
        if item.height > boxHard { throw .oversizeCaptureArea(widthPoints: boxCW, heightPoints: item.height) }
        let bot = min(item.maxY, limit)
        return Span(minY: bot - top > boxHard ? max(top, bot - boxHard) : top, maxY: bot)
    }

    private func applyGapOwnership(_ slice: Span, limit: CGFloat, capture: CGFloat) -> Span {
        let nextIdx = Self.lowerBound(spans) { $0.minY > slice.maxY + eps }
        guard slice.maxY < limit - eps, nextIdx < spans.count else { return slice }
        let next = spans[nextIdx], nextHard = budget(spanCapture(next.minY, next.maxY))
        guard next.minY <= limit + eps, next.height <= nextHard else { return slice }
        let hard = budget(capture), need = next.maxY - nextHard
        if next.minY - slice.minY <= budget(capture, soft: true) { return Span(minY: slice.minY, maxY: next.minY) }
        if next.maxY - slice.maxY <= nextHard { return slice }
        if need <= slice.minY + hard { return Span(minY: slice.minY, maxY: need) }
        let first = Self.lowerBound(spans) { $0.maxY > slice.minY + eps }
        let prev = first < spans.count ? Self.lowerBound(spans, from: first + 1) { $0.minY >= slice.maxY - eps } : 0
        if prev > first + 1 {
            let cand = spans[prev - 1]
            if cand.minY > slice.minY + eps, spans[first].minY < cand.minY - eps, need <= cand.minY + hard {
                return Span(minY: slice.minY, maxY: cand.minY)
            }
        }
        return Span(minY: slice.minY, maxY: min(next.minY, slice.minY + hard))
    }

    private func enforceFinalHardBudget(_ slice: Span, capture: CGFloat) throws(ExportPDFCaptureError) -> Span {
        guard slice.height > budget(capture) + eps else { return slice }
        let start = Self.lowerBound(spans) { $0.maxY > slice.minY + eps }
        let sub = spans[start ..< Self.lowerBound(spans, from: start) { $0.minY >= slice.maxY - eps }]
        var list: [Span] = []
        if let first = sub.first {
            if first.minY > slice.minY + eps { list.append(Span(minY: first.minY, maxY: slice.maxY)) }
            list.append(Span(minY: max(slice.minY, first.minY), maxY: first.maxY))
        }
        for item in sub {
            if item.minY > slice.minY + eps { list.append(Span(minY: slice.minY, maxY: item.minY)) }
            if item.maxY < slice.maxY - eps { list.append(Span(minY: slice.minY, maxY: item.maxY)) }
        }
        if let best = list.filter({
            $0.height > eps && hasOverlap($0.minY, $0.maxY) && $0.height <= budget(spanCapture($0.minY, $0.maxY)) + eps
        }).max(by: { $0.height < $1.height }) { return best }
        if let first = sub.first {
            throw .oversizeCaptureArea(widthPoints: spanCapture(first.minY, first.maxY), heightPoints: first.height)
        }
        throw .emptyDocument
    }

    private func appendTail(_ pages: inout [Planner.Page], last: Span, pEnd: CGFloat) {
        func appendSlices(from start: CGFloat) {
            let hard = budget(spanCapture(start, pEnd)); var top = start
            while top < pEnd - eps {
                let bot = min(pEnd, top + hard); pages.append(makePage(top, bot)); top = bot
            }
        }
        guard let tail = pages.last, tail.rect.minY < lastMax - eps else { appendSlices(from: lastMax); return }
        if pEnd - tail.rect.minY <= budget(spanCapture(tail.rect.minY, pEnd), soft: true) {
            pages[pages.count - 1] = makePage(tail.rect.minY, pEnd); return
        }
        while let cur = pages.last, cur.rect.maxY > last.minY + eps {
            pages.removeLast()
            if cur.rect.minY < last.minY - eps {
                let clipped = makePage(cur.rect.minY, last.minY)
                if hasOverlap(clipped.rect.minY, clipped.rect.maxY) { pages.append(clipped) }; break
            }
        }
        if pEnd - last.minY <= budget(spanCapture(last.minY, pEnd)) { pages.append(makePage(last.minY, pEnd)) } else {
            pages.append(makePage(last.minY, lastMax)); appendSlices(from: lastMax)
        }
    }
}

private extension PDFPagePlannerCore {
    func spanCapture(_ top: CGFloat, _ bottom: CGFloat) -> CGFloat {
        Planner.captureWidth(for: pageWidth(top, bottom), contentWidth: cWidth)
    }

    func makePage(_ top: CGFloat, _ bottom: CGFloat) -> Planner.Page {
        let cw = spanCapture(top, bottom)
        return .init(rect: CGRect(x: 0, y: top, width: cw, height: bottom - top), scale: Planner.pageScale(width: cw))
    }

    func budget(_ width: CGFloat, soft: Bool = false) -> CGFloat {
        let hard = min(Planner.maximumSide, Planner.captureAreaBudget / max(width, 1))
        return soft ? (aspect.map { min(hard, width * $0) } ?? hard) : hard
    }

    func pageWidth(_ top: CGFloat, _ bottom: CGFloat) -> CGFloat {
        guard !extents.isEmpty else { return baseline }
        let upper = Self.lowerBound(extents) { $0.minY >= bottom - eps }
        var width = baseline; let minStart = top + eps - maxExtH
        for idx in stride(from: upper - 1, through: 0, by: -1) {
            let ext = extents[idx]; if ext.minY < minStart { break }
            if ext.maxY > top + eps { width = max(width, ceil(ext.maxX)) }
        }
        return min(cWidth, width)
    }

    func hasOverlap(_ minY: CGFloat, _ maxY: CGFloat) -> Bool {
        let idx = Self.lowerBound(spans) { $0.maxY > minY + eps }
        return idx < spans.count && spans[idx].minY < maxY - eps
    }

    static func lowerBound<T>(_ items: [T], from start: Int = 0, where pred: (T) -> Bool) -> Int {
        var lo = start, hi = items.count
        while lo < hi {
            let mid = (lo + hi) / 2; if pred(items[mid]) { hi = mid } else { lo = mid + 1 }
        }
        return lo
    }

    static func mergeSpans(_ spans: [Span], gap: CGFloat) -> [Span] {
        var merged: [Span] = []; merged.reserveCapacity(spans.count)
        for span in spans.sorted(by: { $0.minY < $1.minY }) {
            if let last = merged.last, span.minY < last.maxY - gap {
                merged[merged.count - 1] = Span(minY: last.minY, maxY: max(last.maxY, span.maxY))
            } else { merged.append(span) }
        }
        return merged
    }

    static func intervalContaining(_ pos: CGFloat, in spans: [Span], eps: CGFloat) -> Span? {
        let idx = lowerBound(spans) { $0.minY >= pos }; guard idx > 0 else { return nil }
        let cand = spans[idx - 1]; return cand.minY + eps < pos && pos < cand.maxY - eps ? cand : nil
    }

    static func buildWindows(_ extents: [Planner.WidthExtent], spans: [Span], thresh: CGFloat, end: CGFloat) -> [Span] {
        let wide = extents.filter { $0.maxX > thresh }.map { Span(minY: $0.minY, maxY: $0.maxY) }
        let snapped = mergeSpans(mergeSpans(wide, gap: -0.0001).compactMap { run in
            let lo = max(0, intervalContaining(run.minY, in: spans, eps: 0.5)?.minY ?? run.minY)
            let hi = min(end, intervalContaining(run.maxY, in: spans, eps: 0.5)?.maxY ?? run.maxY)
            return hi > lo ? Span(minY: lo, maxY: hi) : nil
        }, gap: 0.5)
        var windows: [Span] = []
        for idx in snapped.indices {
            let run = snapped[idx], prevMax = idx > 0 ? snapped[idx - 1].maxY : 0
            let nextMin = idx + 1 < snapped.count ? snapped[idx + 1].minY : end
            let before = lowerBound(spans) { $0.maxY > run.minY }, after = lowerBound(spans) { $0.minY >= run.maxY }
            let topLo = max(prevMax, before > 0 ? spans[before - 1].maxY : 0)
            let botHi = min(nextMin, after < spans.count ? spans[after].minY : end)
            for cand in [Span(minY: topLo, maxY: run.minY), Span(minY: run.maxY, maxY: botHi)] {
                if cand.maxY >= cand.minY, !windows.contains(cand) { windows.append(cand) }
            }
        }
        return windows.sorted { $0.minY < $1.minY }
    }
}
