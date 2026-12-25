import CoreGraphics
import Foundation

/// O(N log N) variable-height, per-page-width PDF and Print page planner (`docs/export-gates.md` D4).
public enum ExportPDFPagePlanner {
    public static let maximumSide: CGFloat = 14400
    public static let captureAreaBudget: CGFloat = 536_870_912
    public static let printWideFraction: CGFloat = 0.9
    public static let widePageSlack: CGFloat = 200

    public struct Span: Equatable, Sendable {
        public let minY: CGFloat
        public let maxY: CGFloat
        public var height: CGFloat {
            maxY - minY
        }

        public init(minY: CGFloat, maxY: CGFloat) {
            self.minY = minY; self.maxY = maxY
        }
    }

    public struct WidthExtent: Equatable, Sendable {
        public let minY: CGFloat
        public let maxY: CGFloat
        public let maxX: CGFloat
        public init(minY: CGFloat, maxY: CGFloat, maxX: CGFloat) {
            self.minY = minY; self.maxY = maxY; self.maxX = maxX
        }
    }

    public struct Page: Equatable, Sendable {
        public let rect: CGRect
        public let scale: CGFloat
        public init(rect: CGRect, scale: CGFloat) {
            self.rect = rect; self.scale = scale
        }
    }

    public struct Plan: Equatable, Sendable {
        public let pages: [Page]
        public let droppedTrailingBlankPages: Int
        public init(pages: [Page], droppedTrailingBlankPages: Int = 0) {
            self.pages = pages; self.droppedTrailingBlankPages = droppedTrailingBlankPages
        }
    }

    public static func pageScale(width: CGFloat) -> CGFloat {
        guard width > maximumSide, width.isFinite else { return 1 }
        return maximumSide / width
    }

    static func captureWidth(for width: CGFloat, contentWidth: CGFloat) -> CGFloat {
        guard width > maximumSide else { return width }
        return min(width + widePageSlack, contentWidth + widePageSlack)
    }

    public static func plan(
        contentSize: CGSize,
        baselineWidth: CGFloat,
        unsplittable: [Span],
        widthExtents: [WidthExtent],
        targetAspect: CGFloat? = nil,
        paintedBottom: CGFloat? = nil,
        bottomInset: CGFloat = 0
    ) throws(ExportPDFCaptureError) -> Plan {
        let planner = try Planner(
            contentSize: contentSize, baselineWidth: baselineWidth, unsplittable: unsplittable,
            widthExtents: widthExtents, targetAspect: targetAspect, paintedBottom: paintedBottom
        )
        return try planner.build(bottomInset: bottomInset)
    }
}

private struct Planner {
    struct Bounds { let top: CGFloat; let bottom: CGFloat }

    let eps: CGFloat = 0.5
    let contentWidth: CGFloat, contentHeight: CGFloat, baseline: CGFloat
    let aspect: CGFloat?, lastSpanMax: CGFloat, paintedEnd: CGFloat?, end: CGFloat, maxExtentHeight: CGFloat
    let intervals: [ExportPDFPagePlanner.Span]
    let extents: [ExportPDFPagePlanner.WidthExtent]
    let windows: [ExportPDFGapWindow]

    init(
        contentSize: CGSize,
        baselineWidth: CGFloat,
        unsplittable: [ExportPDFPagePlanner.Span],
        widthExtents: [ExportPDFPagePlanner.WidthExtent],
        targetAspect: CGFloat?,
        paintedBottom: CGFloat?
    ) throws(ExportPDFCaptureError) {
        let width = contentSize.width
        let height = contentSize.height
        guard width > 0, height > 0, width.isFinite, height.isFinite else { throw .emptyDocument }
        let base = min(width, max(baselineWidth.isFinite ? baselineWidth : 1, 1))
        let asp = targetAspect.flatMap { $0.isFinite && $0 > 0.01 ? $0 : nil }
        let tol: CGFloat = 0.5
        let merged = ExportPDFSpanMath.mergeSpans(unsplittable.filter { $0.maxY > $0.minY }, gap: tol)
        let lastMax = merged.last?.maxY ?? 0
        let pEnd = paintedBottom
            .map { min(height, max($0.isFinite ? $0 : 0, lastMax)) }
            .flatMap { $0 > tol ? $0 : nil }
        let finalEnd = pEnd ?? height
        guard finalEnd > 0 else { throw .emptyDocument }
        let filtered = widthExtents.filter { $0.maxY > $0.minY && $0.maxX > base }.sorted { $0.minY < $1.minY }
        let threshold = asp == nil ? ExportPDFPagePlanner.maximumSide : base / ExportPDFPagePlanner.printWideFraction

        contentWidth = width; contentHeight = height; baseline = base; aspect = asp
        intervals = merged; lastSpanMax = lastMax; paintedEnd = pEnd; end = finalEnd
        extents = filtered
        maxExtentHeight = filtered.reduce(0) { max($0, $1.maxY - $1.minY) }
        windows = ExportPDFSpanMath.buildWindows(
            extents: filtered, intervals: merged, threshold: threshold, end: finalEnd, eps: tol
        )
    }

    func build(bottomInset: CGFloat) throws(ExportPDFCaptureError) -> ExportPDFPagePlanner.Plan {
        let pageEnd = paintedEnd == nil ? end : (intervals.last?.maxY ?? end)
        var pages: [ExportPDFPagePlanner.Page] = []
        var top: CGFloat = 0
        while top < pageEnd - eps {
            let limit = min(pageEnd, pageLimit(after: top))
            if limit > top + eps, limit < pageEnd - eps, !intervals.isEmpty,
               !hasIntervalIntersecting(minY: top, maxY: limit)
            { top = limit; continue }
            let page = try pageFromTop(top, limit: limit)
            guard page.rect.maxY > top + eps else { throw .emptyDocument }
            if !hasIntervalIntersecting(minY: page.rect.minY, maxY: page.rect.maxY),
               let nextIdx = firstIntervalStarting(atOrAfter: page.rect.maxY - eps)
            { top = intervals[nextIdx].minY; continue }
            pages.append(page)
            top = page.rect.maxY
        }
        if let paintedEnd, let lastInterval = intervals.last, paintedEnd > lastSpanMax + eps {
            appendPaintedTail(to: &pages, lastInterval: lastInterval, paintedEnd: paintedEnd)
        }
        let dropped = dropTrailingBlankPages(from: &pages, bottomInset: bottomInset)
        return .init(pages: pages, droppedTrailingBlankPages: dropped)
    }

    private func pageFromTop(_ top: CGFloat, limit: CGFloat) throws(ExportPDFCaptureError) -> ExportPDFPagePlanner
        .Page
    {
        var width = baseline
        while true {
            let capture = ExportPDFPagePlanner.captureWidth(for: width, contentWidth: contentWidth)
            var bounds = try initialBounds(top: top, limit: limit, capture: capture)
            bounds = applyGapOwnership(bounds, limit: limit, capture: capture)
            let measured = pageWidth(top: bounds.top, bottom: bounds.bottom)
            if measured > width { width = measured; continue }
            bounds = try enforceFinalHardBudget(bounds, capture: capture)
            return makePage(top: bounds.top, bottom: bounds.bottom)
        }
    }

    private func initialBounds(top: CGFloat, limit: CGFloat, capture: CGFloat) throws(ExportPDFCaptureError) -> Bounds {
        let target = top + softBudget(capture)
        guard target < limit - eps else { return Bounds(top: top, bottom: limit) }
        if let hit = ExportPDFSpanMath.intervalContaining(target, in: intervals, eps: eps) {
            if hit.minY > top + eps, hasIntervalIntersecting(minY: top, maxY: hit.minY) {
                return Bounds(top: top, bottom: hit.minY)
            }
            return try extensionBounds(hit, from: top, limit: limit)
        }
        let bounds = Bounds(top: top, bottom: target)
        guard !hasIntervalIntersecting(minY: bounds.top, maxY: bounds.bottom) else { return bounds }
        if let idx = firstIntervalEnding(after: bounds.bottom + eps), intervals[idx].minY < limit - eps {
            return try extensionBounds(intervals[idx], from: bounds.top, limit: limit)
        }
        return bounds
    }

    private func extensionBounds(
        _ interval: ExportPDFPagePlanner.Span, from top: CGFloat, limit: CGFloat
    ) throws(ExportPDFCaptureError) -> Bounds {
        let boxCapture = ExportPDFPagePlanner.captureWidth(
            for: pageWidth(top: interval.minY, bottom: interval.maxY), contentWidth: contentWidth
        )
        let boxHard = hardBudget(boxCapture)
        if interval.height > ExportPDFPagePlanner.maximumSide {
            throw .oversizeAtomicBox(heightPoints: interval.height)
        }
        if interval.height > boxHard {
            throw .oversizeCaptureArea(widthPoints: boxCapture, heightPoints: interval.height)
        }
        let bottom = min(interval.maxY, limit)
        return Bounds(top: bottom - top > boxHard ? max(top, bottom - boxHard) : top, bottom: bottom)
    }

    private func applyGapOwnership(_ bounds: Bounds, limit: CGFloat, capture: CGFloat) -> Bounds {
        guard bounds.bottom < limit - eps,
              let nextIdx = firstIntervalStarting(after: bounds.bottom + eps) else { return bounds }
        let next = intervals[nextIdx]
        guard next.minY <= limit + eps else { return bounds }
        let nextCapture = ExportPDFPagePlanner.captureWidth(
            for: pageWidth(top: next.minY, bottom: next.maxY), contentWidth: contentWidth
        )
        let nextHard = hardBudget(nextCapture)
        guard next.height <= nextHard else { return bounds }
        let hard = hardBudget(capture)
        let need = next.maxY - nextHard
        if next.minY - bounds.top <= softBudget(capture) { return Bounds(top: bounds.top, bottom: next.minY) }
        if next.maxY - bounds.bottom <= nextHard { return bounds }
        if need <= bounds.top + hard { return Bounds(top: bounds.top, bottom: need) }
        if let start = backoffStart(before: bounds.bottom, top: bounds.top), need <= start + hard {
            return Bounds(top: bounds.top, bottom: start)
        }
        return Bounds(top: bounds.top, bottom: min(next.minY, bounds.top + hard))
    }

    private func enforceFinalHardBudget(
        _ bounds: Bounds, capture: CGFloat
    ) throws(ExportPDFCaptureError) -> Bounds {
        guard bounds.bottom - bounds.top > hardBudget(capture) + eps else { return bounds }
        let slice = intervals[intersectingRange(minY: bounds.top, maxY: bounds.bottom)]
        let candidates = hardBudgetCandidates(for: bounds, in: slice)
        if let best = selectBestCandidate(candidates) { return best }
        if let first = slice.first {
            let cw = ExportPDFPagePlanner.captureWidth(
                for: pageWidth(top: first.minY, bottom: first.maxY), contentWidth: contentWidth
            )
            throw .oversizeCaptureArea(widthPoints: cw, heightPoints: first.height)
        }
        throw .emptyDocument
    }

    private func hardBudgetCandidates(
        for bounds: Bounds, in slice: ArraySlice<ExportPDFPagePlanner.Span>
    ) -> [Bounds] {
        var list: [Bounds] = []
        if let first = slice.first {
            if first.minY > bounds.top + eps { list.append(Bounds(top: first.minY, bottom: bounds.bottom)) }
            list.append(Bounds(top: max(bounds.top, first.minY), bottom: first.maxY))
        }
        for item in slice {
            if item.minY > bounds.top + eps { list.append(Bounds(top: bounds.top, bottom: item.minY)) }
            if item.maxY < bounds.bottom - eps { list.append(Bounds(top: bounds.top, bottom: item.maxY)) }
        }
        return list
    }

    private func selectBestCandidate(_ candidates: [Bounds]) -> Bounds? {
        candidates.filter { cand in
            guard cand.bottom > cand.top + eps, hasIntervalIntersecting(minY: cand.top, maxY: cand.bottom) else {
                return false
            }
            let cw = ExportPDFPagePlanner.captureWidth(
                for: pageWidth(top: cand.top, bottom: cand.bottom), contentWidth: contentWidth
            )
            return cand.bottom - cand.top <= hardBudget(cw) + eps
        }.max { ($0.bottom - $0.top) < ($1.bottom - $1.top) }
    }
}

private extension Planner {
    func appendPaintedTail(
        to pages: inout [ExportPDFPagePlanner.Page],
        lastInterval: ExportPDFPagePlanner.Span,
        paintedEnd: CGFloat
    ) {
        guard let lastPage = pages.last, lastPage.rect.minY < lastSpanMax - eps else {
            appendTailSlices(to: &pages, from: lastSpanMax, to: paintedEnd); return
        }
        let extCapture = ExportPDFPagePlanner.captureWidth(
            for: pageWidth(top: lastPage.rect.minY, bottom: paintedEnd), contentWidth: contentWidth
        )
        if paintedEnd - lastPage.rect.minY <= softBudget(extCapture) {
            pages[pages.count - 1] = makePage(top: lastPage.rect.minY, bottom: paintedEnd); return
        }
        let tailCapture = ExportPDFPagePlanner.captureWidth(
            for: pageWidth(top: lastInterval.minY, bottom: paintedEnd), contentWidth: contentWidth
        )
        truncatePages(&pages, at: lastInterval.minY)
        if paintedEnd - lastInterval.minY <= hardBudget(tailCapture) {
            pages.append(makePage(top: lastInterval.minY, bottom: paintedEnd))
        } else {
            pages.append(makePage(top: lastInterval.minY, bottom: lastSpanMax))
            appendTailSlices(to: &pages, from: lastSpanMax, to: paintedEnd)
        }
    }

    func truncatePages(_ pages: inout [ExportPDFPagePlanner.Page], at cutY: CGFloat) {
        while let last = pages.last, last.rect.maxY > cutY + eps {
            pages.removeLast()
            if last.rect.minY < cutY - eps {
                let clipped = makePage(top: last.rect.minY, bottom: cutY)
                if hasIntervalIntersecting(minY: clipped.rect.minY, maxY: clipped.rect.maxY) { pages.append(clipped) }
                break
            }
        }
    }

    func appendTailSlices(to pages: inout [ExportPDFPagePlanner.Page], from start: CGFloat, to targetEnd: CGFloat) {
        let width = pageWidth(top: start, bottom: targetEnd)
        let hard = hardBudget(ExportPDFPagePlanner.captureWidth(for: width, contentWidth: contentWidth))
        var top = start
        while top < targetEnd - eps {
            let bottom = min(targetEnd, top + hard)
            pages.append(makePage(top: top, bottom: bottom))
            top = bottom
        }
    }

    func dropTrailingBlankPages(from pages: inout [ExportPDFPagePlanner.Page], bottomInset: CGFloat) -> Int {
        if let paintedEnd {
            let inset = max(0, bottomInset.isFinite ? bottomInset : 0)
            let excess = contentHeight - paintedEnd - inset
            return excess > 1 ? Int(ceil(excess / softBudget(baseline))) : 0
        }
        var dropped = 0
        while pages.count > 1, !intervals.isEmpty, let last = pages.last,
              !hasIntervalIntersecting(minY: last.rect.minY, maxY: last.rect.maxY)
        {
            pages.removeLast()
            dropped += 1
        }
        return dropped
    }

    func makePage(top: CGFloat, bottom: CGFloat) -> ExportPDFPagePlanner.Page {
        let cw = ExportPDFPagePlanner.captureWidth(for: pageWidth(top: top, bottom: bottom), contentWidth: contentWidth)
        return .init(
            rect: CGRect(x: 0, y: top, width: cw, height: bottom - top),
            scale: ExportPDFPagePlanner.pageScale(width: cw)
        )
    }

    func hardBudget(_ width: CGFloat) -> CGFloat {
        min(ExportPDFPagePlanner.maximumSide, ExportPDFPagePlanner.captureAreaBudget / max(width, 1))
    }

    func softBudget(_ width: CGFloat) -> CGFloat {
        guard let aspect else { return hardBudget(width) }
        return min(hardBudget(width), width * aspect)
    }

    func pageWidth(top: CGFloat, bottom: CGFloat) -> CGFloat {
        guard !extents.isEmpty else { return baseline }
        let upper = ExportPDFSpanMath.lowerBound(extents) { $0.minY >= bottom - eps }
        var width = baseline
        let minStart = top + eps - maxExtentHeight
        for idx in stride(from: upper - 1, through: 0, by: -1) {
            let ext = extents[idx]
            if ext.minY < minStart { break }
            if ext.maxY > top + eps { width = max(width, ceil(ext.maxX)) }
        }
        return min(contentWidth, width)
    }

    func pageLimit(after top: CGFloat) -> CGFloat {
        let idx = ExportPDFSpanMath.lowerBound(windows) { $0.lo > top + eps }
        return idx < windows.count ? windows[idx].hi : end
    }

    func backoffStart(before bottom: CGFloat, top: CGFloat) -> CGFloat? {
        guard let earliestIdx = firstIntervalEnding(after: top + eps) else { return nil }
        let idx = ExportPDFSpanMath.lowerBound(intervals, from: earliestIdx + 1) { $0.minY >= bottom - eps }
        guard idx > earliestIdx + 1 else { return nil }
        let cand = intervals[idx - 1]
        return cand.minY > top + eps && intervals[earliestIdx].minY < cand.minY - eps ? cand.minY : nil
    }

    func firstIntervalEnding(after value: CGFloat) -> Int? {
        firstIntervalIndex { $0.maxY > value }
    }

    func firstIntervalStarting(after value: CGFloat) -> Int? {
        firstIntervalIndex { $0.minY > value }
    }

    func firstIntervalStarting(atOrAfter value: CGFloat) -> Int? {
        firstIntervalIndex { $0.minY >= value }
    }

    func firstIntervalIndex(where predicate: (ExportPDFPagePlanner.Span) -> Bool) -> Int? {
        let idx = ExportPDFSpanMath.lowerBound(intervals, where: predicate)
        return idx < intervals.count ? idx : nil
    }

    func hasIntervalIntersecting(minY: CGFloat, maxY: CGFloat) -> Bool {
        guard let lo = firstIntervalEnding(after: minY + eps) else { return false }
        return intervals[lo].minY < maxY - eps
    }

    func intersectingRange(minY: CGFloat, maxY: CGFloat) -> Range<Int> {
        guard let start = firstIntervalEnding(after: minY + eps) else { return 0 ..< 0 }
        let stop = ExportPDFSpanMath.lowerBound(intervals, from: start) { $0.minY >= maxY - eps }
        return start ..< stop
    }
}
