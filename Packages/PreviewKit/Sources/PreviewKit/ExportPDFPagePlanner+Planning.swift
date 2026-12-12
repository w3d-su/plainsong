import CoreGraphics
import Foundation

private let epsilon: CGFloat = 0.5
private let measurementTolerance: CGFloat = 0.001

private extension [ExportPDFPagePlanner.Span] {
    func boundary(where matches: (Element) -> Bool) -> Int {
        var lower = startIndex
        var upper = endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if matches(self[middle]) {
                upper = middle
            } else {
                lower = middle + 1
            }
        }
        return lower
    }

    func firstBeyond(_ position: CGFloat) -> Element? {
        self[boundary { $0.maxY > position + epsilon }...].first
    }

    func containing(_ position: CGFloat) -> Element? {
        guard let span = firstBeyond(position), span.minY + epsilon < position else { return nil }
        return span
    }

    func intersects(_ bounds: Element) -> Bool {
        // A rule thinner than the overlap tolerance can fill a whole short page.
        if bounds.height <= epsilon {
            let index = boundary { $0.maxY > bounds.minY }
            return index < count && self[index].minY < bounds.maxY
        }
        guard let first = firstBeyond(bounds.minY) else { return false }
        return first.minY < bounds.maxY - epsilon
    }

    func merged(includingTouching: Bool = false) -> Self {
        var result: Self = []
        result.reserveCapacity(count)
        for span in self where span.maxY > span.minY {
            if let last = result.last {
                if span.maxY <= last.maxY { continue }
                if includingTouching ? span.minY <= last.maxY : span.minY < last.maxY - epsilon {
                    result[result.count - 1] = Element(minY: last.minY, maxY: span.maxY)
                    continue
                }
            }
            result.append(span)
        }
        return result
    }
}

extension ExportPDFPagePlanner {
    private struct WidthIndex {
        let sorted: [WidthExtent]
        private let subtreeEnds: [CGFloat]

        init(_ extents: [WidthExtent]) {
            let ordered = extents.sorted { $0.minY < $1.minY }
            var ends = [CGFloat](repeating: 0, count: ordered.count)
            func build(_ range: Range<Int>) -> CGFloat {
                guard !range.isEmpty else { return -.infinity }
                let middle = range.lowerBound + range.count / 2
                let left = build(range.lowerBound ..< middle)
                let right = build((middle + 1) ..< range.upperBound)
                ends[middle] = max(ordered[middle].maxY, left, right)
                return ends[middle]
            }
            _ = build(ordered.indices)
            sorted = ordered
            subtreeEnds = ends
        }

        func width(in bounds: Span, baseline: CGFloat) -> CGFloat {
            var width = baseline
            func visit(_ range: Range<Int>) {
                guard !range.isEmpty, sorted[range.lowerBound].minY < bounds.maxY - epsilon else { return }
                let middle = range.lowerBound + range.count / 2
                guard subtreeEnds[middle] > bounds.minY + epsilon else { return }
                visit(range.lowerBound ..< middle)
                let extent = sorted[middle]
                guard extent.minY < bounds.maxY - epsilon else { return }
                if extent.maxY > bounds.minY + epsilon { width = max(width, ceil(extent.maxX)) }
                visit((middle + 1) ..< range.upperBound)
            }
            visit(sorted.indices)
            return width
        }
    }

    struct Layout {
        private let baseline: CGFloat
        private let contentWidth: CGFloat
        private let aspect: CGFloat?
        private let spans: [Span]
        private let widths: WidthIndex

        init(baseline: CGFloat, contentWidth: CGFloat, aspect: CGFloat?, spans: [Span], extents: [WidthExtent]) {
            self.baseline = baseline
            self.contentWidth = contentWidth
            self.aspect = aspect
            self.spans = spans.filter { $0.maxY > $0.minY }.sorted { $0.minY < $1.minY }.merged()
            widths = WidthIndex(extents.filter { $0.maxY > $0.minY && $0.maxX > baseline })
        }

        func plan(
            height: CGFloat, paintedBottom: CGFloat?, bottomInset: CGFloat
        ) throws(ExportPDFCaptureError) -> Plan {
            let paintedEnd = paintedBottom
                .map { min(height, max($0.isFinite ? $0 : 0, spans.last?.maxY ?? 0)) }
                .flatMap { $0 > epsilon ? $0 : nil }
            let end = paintedEnd ?? height
            let pageEnd = paintedEnd == nil ? end : min(end, spans.last?.maxY ?? end)
            var pages = try paginate(until: pageEnd, windows: gapWindows(end: end))
            var dropped = 0
            if let paintedEnd {
                if let last = spans.last, last.maxY < paintedEnd {
                    try finishTail(&pages, last: last, end: paintedEnd)
                }
                let excess = height - paintedEnd - max(0, bottomInset.isFinite ? bottomInset : 0)
                if excess > 1 {
                    guard let count = Int(exactly: ceil(excess / softBudget(baseline))) else {
                        throw .geometryUnstable
                    }
                    dropped = count
                }
            } else if !spans.isEmpty {
                while pages.count > 1, let last = pages.last,
                      !spans.intersects(Span(minY: last.rect.minY, maxY: last.rect.maxY))
                {
                    pages.removeLast()
                    dropped += 1
                }
            }
            return Plan(pages: pages, droppedTrailingBlankPages: dropped)
        }

        private func gapWindows(end: CGFloat) -> [Span] {
            let threshold = aspect == nil ? maximumSide : baseline / printWideFraction
            let wide = widths.sorted.filter { $0.maxX > threshold }.map { Span(minY: $0.minY, maxY: $0.maxY) }
            let runs = wide.merged(includingTouching: true).map { run in
                Span(
                    minY: max(0, spans.containing(run.minY)?.minY ?? run.minY),
                    maxY: min(end, spans.containing(run.maxY)?.maxY ?? run.maxY)
                )
            }.sorted { $0.minY < $1.minY }.merged()
            var windows: [Span] = []
            for (index, run) in runs.enumerated() {
                let before = spans.boundary { $0.maxY > run.minY }
                let after = spans.boundary { $0.minY >= run.maxY }
                let previous = index == 0 ? 0 : runs[index - 1].maxY
                let next = index + 1 == runs.count ? end : runs[index + 1].minY
                let low = max(previous, spans[..<before].last?.maxY ?? 0)
                let high = min(next, spans[after...].first?.minY ?? end)
                let leading = Span(minY: low, maxY: run.minY)
                if low <= run.minY, windows.last != leading { windows.append(leading) }
                if high >= run.maxY { windows.append(Span(minY: run.maxY, maxY: high)) }
            }
            return windows
        }

        private func paginate(until end: CGFloat, windows: [Span]) throws(ExportPDFCaptureError) -> [Page] {
            var pages: [Page] = []
            var top: CGFloat = 0
            var pending = windows[...]
            while top < end - epsilon || (top == 0 && end > 0) {
                while let window = pending.first, window.minY <= top + epsilon {
                    pending.removeFirst()
                }
                let limit = min(end, pending.first?.maxY ?? end)
                if limit < end - epsilon, !spans.isEmpty, !spans.intersects(Span(minY: top, maxY: limit)) {
                    top = limit
                    continue
                }
                let page = try nextPage(top: top, limit: limit)
                let occupied = spans.intersects(Span(minY: page.rect.minY, maxY: page.rect.maxY))
                guard page.rect.maxY > top, occupied || page.rect.maxY > top + epsilon || page.rect.maxY == end
                else { throw .emptyDocument }
                if !occupied, let next = spans.firstBeyond(page.rect.maxY), next.minY > top {
                    top = next.minY
                    continue
                }
                pages.append(page)
                top = page.rect.maxY
            }
            return pages
        }

        private func capture(_ bounds: Span) -> CGFloat {
            let width = min(contentWidth, widths.width(in: bounds, baseline: baseline))
            return captureWidth(for: width, contentWidth: contentWidth)
        }

        private func hardBudget(_ width: CGFloat) -> CGFloat {
            min(maximumSide, captureAreaBudget / max(width, 1))
        }

        private func softBudget(_ width: CGFloat) -> CGFloat {
            min(hardBudget(width), aspect.map { width * $0 } ?? maximumSide)
        }

        private func page(_ bounds: Span, width: CGFloat) -> Page {
            let rect = CGRect(x: 0, y: bounds.minY, width: width, height: bounds.height)
            return Page(rect: rect, scale: pageScale(width: width))
        }

        private func nextPage(top: CGFloat, limit: CGFloat) throws(ExportPDFCaptureError) -> Page {
            var width = captureWidth(for: baseline, contentWidth: contentWidth)
            while true {
                let initial = try initialBounds(top: top, limit: limit, width: width)
                let bounds = assignGap(after: initial, limit: limit, width: width)
                let measured = capture(bounds)
                if measured > width {
                    width = measured
                    continue
                }
                if bounds.maxY <= (bounds.minY + hardBudget(measured)).nextUp {
                    return page(bounds, width: measured)
                }
                return try fitHardBudget(bounds)
            }
        }

        private func initialBounds(
            top: CGFloat, limit: CGFloat, width: CGFloat
        ) throws(ExportPDFCaptureError) -> Span {
            let target = top + softBudget(width)
            // paginate stops within epsilon of the end. Only the paper aspect has slack.
            if target >= limit - epsilon {
                if limit <= top + hardBudget(width) { return Span(minY: top, maxY: limit) }
                // With no rows to break at, share a real overflow across two usable pages.
                if spans.isEmpty, limit - target > measurementTolerance {
                    return Span(minY: top, maxY: min(target, top + (limit - top) / 2))
                }
            }
            let bounds = Span(minY: top, maxY: target)
            let index = spans.boundary { $0.maxY > target }
            guard let next = spans[index...].first, next.minY < limit - epsilon else { return bounds }
            let earlier = Span(minY: top, maxY: min(next.minY, target))
            if spans.intersects(earlier) { return earlier }
            let hard = try checkedBudget(for: next)
            let bottom = min(next.maxY, limit)
            return Span(minY: max(top, bottom - hard), maxY: bottom)
        }

        private func checkedBudget(for span: Span) throws(ExportPDFCaptureError) -> CGFloat {
            if span.height > maximumSide { throw .oversizeAtomicBox(heightPoints: span.height) }
            let width = capture(span)
            let hard = hardBudget(width)
            if span.height > hard { throw .oversizeCaptureArea(widthPoints: width, heightPoints: span.height) }
            return hard
        }

        private func assignGap(after bounds: Span, limit: CGFloat, width: CGFloat) -> Span {
            let top = bounds.minY
            guard bounds.maxY < limit - epsilon, let next = spans.firstBeyond(bounds.maxY),
                  next.minY > bounds.maxY + epsilon, next.minY <= limit + epsilon
            else { return bounds }
            let nextHard = hardBudget(capture(next))
            guard next.height <= nextHard else { return bounds }
            if next.minY - top <= softBudget(width) { return Span(minY: top, maxY: min(limit, next.minY)) }
            if next.maxY - bounds.maxY <= nextHard { return bounds }
            let need = next.maxY - nextHard
            let hard = hardBudget(width)
            if need <= top + hard { return Span(minY: top, maxY: min(limit, need)) }
            let boundary = spans.boundary { $0.minY >= bounds.maxY - epsilon }
            if let start = spans[..<boundary].last?.minY, start > top + epsilon, need <= start + hard,
               spans.intersects(Span(minY: top, maxY: start))
            {
                return Span(minY: top, maxY: start)
            }
            return Span(minY: top, maxY: min(limit, next.minY, top + hard))
        }

        private func fitHardBudget(_ bounds: Span) throws(ExportPDFCaptureError) -> Page {
            let start = spans.boundary { $0.maxY > bounds.minY + epsilon }
            guard let first = spans[start...].first, first.minY < bounds.maxY - epsilon else { throw .emptyDocument }
            _ = try checkedBudget(for: first)
            var best: Page?
            func consider(_ candidate: Span) {
                guard candidate.height > (best?.rect.height ?? epsilon), spans.intersects(candidate) else { return }
                let width = capture(candidate)
                if candidate.maxY <= (candidate.minY + hardBudget(width)).nextUp {
                    best = page(candidate, width: width)
                }
            }
            if first.minY > bounds.minY + epsilon { consider(Span(minY: first.minY, maxY: bounds.maxY)) }
            consider(Span(minY: max(bounds.minY, first.minY), maxY: min(first.maxY, bounds.maxY)))
            for span in spans[start...] {
                if span.minY >= bounds.maxY - epsilon { break }
                consider(Span(minY: bounds.minY, maxY: span.minY))
                if span.maxY < bounds.maxY - epsilon { consider(Span(minY: bounds.minY, maxY: span.maxY)) }
            }
            guard let best else { throw .emptyDocument }
            return best
        }

        private func finishTail(_ pages: inout [Page], last: Span, end: CGFloat) throws(ExportPDFCaptureError) {
            if let previous = pages.last, previous.rect.minY < last.maxY {
                let extended = Span(minY: previous.rect.minY, maxY: end)
                let width = capture(extended)
                let shortTail = last.maxY >= end - epsilon
                if extended.height <= hardBudget(width), shortTail || extended.height <= softBudget(width) + epsilon {
                    pages[pages.count - 1] = page(extended, width: width)
                    return
                }
                // DOM rounding alone must not relocate a row already at the capture cap.
                if shortTail { return }
                while let final = pages.last, final.rect.maxY > last.minY {
                    pages.removeLast()
                    let prefix = Span(minY: final.rect.minY, maxY: last.minY)
                    if prefix.height > epsilon, spans.intersects(prefix) {
                        pages.append(page(prefix, width: capture(prefix)))
                        break
                    }
                }
                let combined = Span(minY: last.minY, maxY: end)
                let combinedWidth = capture(combined)
                if combined.height <= hardBudget(combinedWidth) {
                    pages.append(page(combined, width: combinedWidth))
                    return
                }
                pages.append(page(last, width: capture(last)))
            }
            let hard = hardBudget(capture(Span(minY: last.maxY, maxY: end)))
            var top = last.maxY
            while top < end - epsilon {
                let tail = Span(minY: top, maxY: min(end, top + hard))
                guard tail.maxY > top else { throw .geometryUnstable }
                pages.append(page(tail, width: capture(tail)))
                top = tail.maxY
            }
        }
    }
}
