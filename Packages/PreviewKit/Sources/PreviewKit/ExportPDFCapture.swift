import CoreGraphics
import Foundation
@preconcurrency import WebKit

public enum ExportPDFCaptureError: Error, Equatable, Sendable {
    case invalidated
    case webContentProcessTerminated
    case geometryUnstable
    case oversizeAtomicBox(heightPoints: CGFloat)
    case oversizeCaptureArea(widthPoints: CGFloat, heightPoints: CGFloat)
    case breakCrossesPositionedContent(String)
    case pageCountMismatch(planned: Int, captured: Int)
    case captureFailed(String)
    case emptyDocument
}

public struct ExportPDFShrunkPage: Equatable, Sendable {
    public let pageNumber: Int
    public let scale: CGFloat
    public init(pageNumber: Int, scale: CGFloat) {
        self.pageNumber = pageNumber; self.scale = scale
    }
}

public struct ExportPDFDocument: Equatable, Sendable {
    public let data: Data
    public let pageCount: Int
    public let plannedPageCount: Int
    public let pageScales: [CGFloat]
    public let pageWidths: [CGFloat]
    public let maximumPageHeight: CGFloat
    public let contentSize: CGSize
    public let droppedTrailingBlankPages: Int
    public let paintedBottom: CGFloat

    public var minimumScale: CGFloat {
        pageScales.min() ?? 1
    }

    public var shrunkPages: [ExportPDFShrunkPage] {
        pageScales.enumerated().compactMap { idx, scale in
            scale < 1 ? ExportPDFShrunkPage(pageNumber: idx + 1, scale: scale) : nil
        }
    }
}

struct ExportSpanMeasurementResult: Sendable {
    let spans: [ExportPDFPagePlanner.Span]
    let offenders: [ExportPositionedOffender]
    let wide: [ExportPDFPagePlanner.WidthExtent]
    let baselineWidth: CGFloat
    let paintedBottom: CGFloat
    let bottomInset: CGFloat
}

struct ExportPositionedOffender: Codable, Equatable, Sendable {
    let tag: String
    let className: String
    let minY: CGFloat
    let maxY: CGFloat
}

extension WKWebView {
    func layoutExportCapture() {
        #if os(macOS)
            layoutSubtreeIfNeeded()
        #else
            setNeedsLayout()
            layoutIfNeeded()
        #endif
    }
}

@MainActor
final class PendingExportPDFPiece {
    private var continuation: CheckedContinuation<Data, Error>?
    var timeoutTask: Task<Void, Never>?

    init(_ continuation: CheckedContinuation<Data, Error>) {
        self.continuation = continuation
    }

    func resolve(_ result: Result<Data, Error>) {
        guard let cont = continuation else { return }
        continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        cont.resume(with: result)
    }
}

struct ExportPDFPieceCapture {
    typealias Capturer = @MainActor (WKPDFConfiguration, @escaping @MainActor (Result<Data, Error>) -> Void) -> Void
    var timeoutNanoseconds: UInt64 = 60_000_000_000
    var capturer: Capturer?
    var pending: PendingExportPDFPiece?
}

@MainActor
private final class PendingExportPDFPieceBox { var piece: PendingExportPDFPiece? }

extension PreviewController {
    public func captureExportPDF(pageAspect: CGFloat? = nil) async throws -> ExportPDFDocument {
        try checkExportAlive()
        try await applyExportOverflowStyle()
        let geometry = try await settleExportGeometry()
        try checkExportAlive()
        let (plan, paintedBottom) = try await measurePagePlan(geometry: geometry, pageAspect: pageAspect)
        try checkExportAlive()
        try Task.checkCancellation()
        let pieces = try await captureExportPages(plan.pages.map(\.rect), inside: geometry)
        let joined = try await joinAndExtractSizes(pieces, scales: plan.pages.map(\.scale))
        return ExportPDFDocument(
            data: joined.data, pageCount: joined.pageSizes.count, plannedPageCount: plan.pages.count,
            pageScales: joined.pageScales, pageWidths: joined.pageSizes.map(\.width),
            maximumPageHeight: joined.pageSizes.map(\.height).max() ?? 0,
            contentSize: geometry, droppedTrailingBlankPages: plan.droppedTrailingBlankPages,
            paintedBottom: paintedBottom
        )
    }

    func checkExportAlive() throws {
        guard !isInvalidated else { throw ExportPDFCaptureError.invalidated }
        guard !webContentProcessTerminated else { throw ExportPDFCaptureError.webContentProcessTerminated }
    }

    func applyExportOverflowStyle() async throws {
        let script = """
        (() => {
          const id = "plainsong-export-layout";
          let style = document.getElementById(id) || Object.assign(document.createElement("style"), { id });
          if (!style.parentNode) document.head.appendChild(style);
          style.textContent = `
            #preview-root table, #preview-root pre, #preview-root pre code,
            #preview-root .plainsong-math-block, #preview-root .plainsong-math-block > .katex-display,
            #preview-root .mermaid-rendered, #preview-root .mermaid-rendered svg {
              overflow: visible !important; max-width: none !important;
            }
            #preview-root table, #preview-root pre, #preview-root pre code,
            #preview-root .plainsong-math-block > .katex-display { width: max-content !important; }
            #preview-root pre, #preview-root pre code { white-space: pre !important; }
            #preview-root .plainsong-math-block > .katex-display { min-width: 0 !important; }
            #preview-root { min-height: 0 !important; }
          `;
          return true;
        })()
        """
        _ = try await evaluateExportJavaScript(script, label: "export overflow style")
    }

    func settleExportGeometry(timeoutNanoseconds: UInt64 = 10_000_000_000) async throws -> CGSize {
        guard webView.bounds.width > 0, webView.bounds.height > 0 else {
            throw ExportPDFCaptureError.geometryUnstable
        }
        let layoutWidth = webView.bounds.width
        let widthScript = "(() => { document.documentElement.style"
            + ".setProperty('min-width', '\(layoutWidth)px', 'important'); return true; })()"
        _ = try await evaluateExportJavaScript(widthScript, label: "export layout width")
        webView.layoutExportCapture()
        let start = DispatchTime.now().uptimeNanoseconds
        var previous: CGSize?
        while DispatchTime.now().uptimeNanoseconds &- start < timeoutNanoseconds {
            try checkExportAlive()
            try Task.checkCancellation()
            var measured = try await measureExportContentSize()
            let target = CGRect(
                origin: .zero,
                size: CGSize(width: max(measured.width, layoutWidth), height: measured.height)
            )
            if webView.frame != target {
                webView.frame = target
                webView.layoutExportCapture()
                measured = try await measureExportContentSize()
            }
            if let prev = previous, sizesMatch(prev, measured), sizesMatch(webView.bounds.size, measured) {
                return measured
            }
            previous = measured
            try await Task.sleep(nanoseconds: 16_000_000)
        }
        throw ExportPDFCaptureError.geometryUnstable
    }

    private func measureExportContentSize() async throws -> CGSize {
        let script = """
        JSON.stringify((() => {
          const root = document.getElementById("preview-root");
          let height = 0;
          if (root) {
            const st = getComputedStyle(root);
            const pad = (parseFloat(st.paddingBottom) || 0) + (parseFloat(st.borderBottomWidth) || 0);
            let bottom = 0;
            for (const el of root.querySelectorAll("*")) bottom = Math.max(bottom, el.getBoundingClientRect().bottom);
            height = bottom > 0 ? bottom + window.scrollY + pad : root.getBoundingClientRect().bottom + window.scrollY;
          }
          return {
            width: Math.max(document.documentElement.scrollWidth, document.body.scrollWidth,
              document.documentElement.clientWidth, document.body.clientWidth),
            height: Math.ceil(height)
          };
        })())
        """
        guard let json = try await evaluateExportJavaScript(script, label: "export content size") as? String,
              let box = try? JSONDecoder().decode(ExportContentSize.self, from: Data(json.utf8)),
              box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0
        else { throw ExportPDFCaptureError.geometryUnstable }
        return CGSize(width: box.width, height: box.height)
    }

    func measureUnsplittableSpans() async throws -> ExportSpanMeasurementResult {
        try await withSpanMeasurement { $0 }
    }

    func measurePagePlan(geometry: CGSize, pageAspect: CGFloat?) async throws -> (ExportPDFPagePlanner.Plan, CGFloat) {
        try await withSpanMeasurement { measured in
            try Task.checkCancellation()
            let plan = try ExportPDFPagePlanner.plan(
                contentSize: geometry, baselineWidth: min(geometry.width, max(measured.baselineWidth, 1)),
                unsplittable: measured.spans, widthExtents: measured.wide, targetAspect: pageAspect,
                paintedBottom: measured.paintedBottom, bottomInset: measured.bottomInset
            )
            for page in plan.pages.dropLast() {
                if let hit = measured.offenders.first(where: {
                    $0.minY + 0.5 < page.rect.maxY && page.rect.maxY < $0.maxY - 0.5
                }) {
                    throw ExportPDFCaptureError.breakCrossesPositionedContent("\(hit.tag).\(hit.className)")
                }
            }
            return (plan, measured.paintedBottom)
        }
    }

    private func withSpanMeasurement<Result: Sendable>(
        _ transform: @escaping @Sendable (ExportSpanMeasurementResult) throws -> Result
    ) async throws -> Result {
        let raw = try await evaluateExportJavaScript(ExportSpanMeasurementCodec.script, label: "unsplittable spans")
        guard let json = raw as? String else { throw ExportPDFCaptureError.geometryUnstable }
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try transform(ExportSpanMeasurementCodec.decode(Data(json.utf8)))
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func captureExportPDFPiece(_ configuration: WKPDFConfiguration) async throws -> Data {
        let box = PendingExportPDFPieceBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                guard !Task.isCancelled else { cont.resume(throwing: CancellationError()); return }
                let piece = PendingExportPDFPiece(cont)
                box.piece = piece
                pdfPieceCapture.pending = piece
                let clearPending: @MainActor () -> Void = { [weak self] in
                    if self?.pdfPieceCapture.pending === piece { self?.pdfPieceCapture.pending = nil }
                }
                let timeout = pdfPieceCapture.timeoutNanoseconds
                piece.timeoutTask = Task {
                    do { try await Task.sleep(nanoseconds: timeout) } catch { return }
                    // BUG-21 fix: clear pending slot on timeout as well as normal completion.
                    clearPending()
                    piece.resolve(.failure(ExportPDFCaptureError.captureFailed("timeout")))
                }
                let finish: @MainActor (Result<Data, Error>) -> Void = { result in
                    clearPending()
                    piece.resolve(result)
                }
                if let capturer = pdfPieceCapture.capturer { capturer(configuration, finish) } else {
                    webView.createPDF(configuration: configuration) { res in Task { @MainActor in finish(res) } }
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                if let piece = box.piece {
                    if self?.pdfPieceCapture.pending === piece { self?.pdfPieceCapture.pending = nil }
                    piece.resolve(.failure(CancellationError()))
                }
            }
        }
    }

    func failPendingExportPDFPiece() {
        let piece = pdfPieceCapture.pending
        pdfPieceCapture.pending = nil
        piece?.resolve(.failure(CancellationError()))
    }

    private func captureExportPages(_ rects: [CGRect], inside contentSize: CGSize) async throws -> [Data] {
        let bounds = CGRect(origin: .zero, size: contentSize)
        var pages: [Data] = []
        pages.reserveCapacity(rects.count)
        for (idx, rect) in rects.enumerated() {
            try checkExportAlive()
            try Task.checkCancellation()
            if let hook = exportPDFCaptureWillCaptureHook { try await hook(idx) }
            let slack = ExportPDFPagePlanner.widePageSlack + 0.5
            guard bounds.insetBy(dx: -slack, dy: -0.5).contains(rect) else {
                throw ExportPDFCaptureError.captureFailed("rect-outside-view")
            }
            let config = WKPDFConfiguration()
            config.rect = rect
            let piece: Data
            do { piece = try await captureExportPDFPiece(config) } catch {
                try checkExportAlive()
                try Task.checkCancellation()
                throw ExportPDFCaptureError.captureFailed(error.localizedDescription)
            }
            let count = CGDataProvider(data: piece as CFData).flatMap(CGPDFDocument.init)?.numberOfPages ?? 0
            guard count == 1 else { throw ExportPDFCaptureError.pageCountMismatch(planned: 1, captured: count) }
            pages.append(piece)
        }
        guard !pages.isEmpty else { throw ExportPDFCaptureError.emptyDocument }
        return pages
    }

    private func joinAndExtractSizes(_ pieces: [Data], scales: [CGFloat]) async throws -> JoinedPDFDocument {
        let customJoiner = exportPDFPageJoiner
        let task = Task.detached(priority: .userInitiated) { () throws -> JoinedPDFDocument in
            try Task.checkCancellation()
            if let customJoiner {
                let joined = try customJoiner(pieces, scales)
                try Task.checkCancellation()
                guard joined.pageScales.count == scales.count else {
                    throw ExportPDFCaptureError.pageCountMismatch(
                        planned: scales.count, captured: joined.pageScales.count
                    )
                }
                guard let doc = CGDataProvider(data: joined.data as CFData).flatMap(CGPDFDocument.init),
                      doc.numberOfPages > 0 else { throw ExportPDFCaptureError.emptyDocument }
                let sizes = try (1 ... doc.numberOfPages).map { num -> CGSize in
                    guard let page = doc.page(at: num) else { throw ExportPDFCaptureError.captureFailed("pdf-page") }
                    return page.getBoxRect(.mediaBox).size
                }
                return JoinedPDFDocument(data: joined.data, pageScales: joined.pageScales, pageSizes: sizes)
            }
            let joined = try ExportPDFPageJoiner.joinWithSizes(pieces, scales: scales)
            guard joined.pageScales.count == scales.count else {
                throw ExportPDFCaptureError.pageCountMismatch(
                    planned: scales.count, captured: joined.pageScales.count
                )
            }
            return joined
        }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func evaluateExportJavaScript(_ script: String, label: String) async throws -> Any? {
        try checkExportAlive()
        try Task.checkCancellation()
        do { return try await evaluateJavaScriptReply(script) } catch {
            try checkExportAlive()
            throw ExportPDFCaptureError.captureFailed("\(label): \(error.localizedDescription)")
        }
    }

    private func sizesMatch(_ lhs: CGSize, _ rhs: CGSize) -> Bool {
        abs(lhs.width - rhs.width) <= 0.5 && abs(lhs.height - rhs.height) <= 0.5
    }
}

private struct ExportContentSize: Codable { let width: Double; let height: Double }
