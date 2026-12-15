import AppKit
import MarkdownCore
import PreviewKit

private actor PDFChannel: PreviewAssetReading {
    private let transport = ExportPDFTransport(input: .standardInput, output: .standardOutput)
    private var finished = false

    func request() throws -> ExportPDFRequest {
        try transport.receive(ExportPDFRequest.self)
    }

    func read(_ request: PreviewAssetReadRequest) throws -> PreviewAssetReadResult {
        try Task.checkCancellation()
        guard !finished else { throw CancellationError() }
        try transport.send(ExportPDFMessage.asset(request.resolvedURL))
        let asset = try transport.receive(ExportPDFAsset.self)
        guard let url = asset.url, let bytes = asset.data else {
            throw PreviewAssetReadFailure.unavailable
        }
        guard bytes.count <= request.maximumByteCount else { throw PreviewAssetReadFailure.tooLarge }
        return PreviewAssetReadResult(
            requestID: request.requestID, coordinatedURL: url, bytes: bytes, access: request.access
        )
    }

    func finish(_ message: ExportPDFMessage, data: Data? = nil) throws {
        finished = true
        try transport.send(message)
        if let data { try transport.output.write(contentsOf: data) }
    }
}

@main
private enum PlainsongPDFRenderer {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        Task { @MainActor in
            let channel = PDFChannel()
            do {
                let request = try await channel.request()
                try await render(request, channel: channel)
                exit(EXIT_SUCCESS)
            } catch {
                exit(EXIT_FAILURE)
            }
        }
        RunLoop.main.run()
    }

    @MainActor private static func render(_ request: ExportPDFRequest, channel: PDFChannel) async throws {
        let controller: PreviewController
        do {
            controller = try await PreviewController.makeHTMLExportController()
        } catch {
            return try await channel.finish(.renderFailed("network-policy: \(error.localizedDescription)"))
        }
        defer { controller.invalidate() }
        controller.webView.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        controller.setAllowsRemoteImages(false)
        controller.setTheme(request.theme)
        controller.setLineBreaks(request.lineBreaks)
        controller.installAssetReader(channel)
        var timing: PreviewRenderTiming?
        controller.renderTimingObserver = { timing = $0 }
        let change = DocumentTextChange(
            text: request.text, version: request.version, fileKind: request.fileKind, fileURL: request.fileURL
        )
        let render = await controller.renderForExport(change, assetContext: request.assets)
        switch render {
        case let .failed(reason, _):
            try await channel.finish(.renderFailed(reason))
        case let .completed(renderID):
            let export = await controller.exportHTML(matchingRenderID: renderID)
            if case let .failed(reason, _, _) = export {
                return try await channel.finish(.renderFailed(reason))
            }
            let document: ExportPDFDocument
            do {
                document = try await controller.captureExportPDF()
            } catch let error as ExportPDFCaptureError {
                return try await channel.finish(.captureFailed(error))
            } catch {
                return try await channel.finish(.renderFailed("pdf-capture: \(error.localizedDescription)"))
            }
            try await channel.finish(
                .ready(bytes: document.data.count, omissions: export.omittedImageCount,
                       shrunkPages: document.shrunkPages, timing: timing),
                data: document.data
            )
        }
    }
}
