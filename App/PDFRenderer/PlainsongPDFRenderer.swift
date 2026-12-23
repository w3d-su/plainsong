import AppKit
import MarkdownCore
import PreviewKit

private actor PDFChannel: PreviewAssetReading {
    // Blocking pipe reads and multi-megabyte writes must not occupy the cooperative pool.
    private let queue = DispatchSerialQueue(label: "app.plainsong.pdf-renderer.channel", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    private let transport: ExportPDFTransport
    private var finished = false

    init() throws {
        // Keep the protocol private before AppKit (or a stray print) can write to stdout.
        let descriptor = fcntl(STDOUT_FILENO, F_DUPFD_CLOEXEC, 3)
        guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let stream = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let sink = open("/dev/null", O_WRONLY | O_CLOEXEC)
        guard sink >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(sink) }
        guard dup2(sink, STDOUT_FILENO) >= 0,
              fcntl(descriptor, F_SETNOSIGPIPE, 1) != -1 else { throw CocoaError(.fileWriteUnknown) }
        transport = ExportPDFTransport(input: .standardInput, output: stream)
    }

    func request() throws -> ExportPDFRequest {
        try transport.receive(ExportPDFRequest.self)
    }

    func read(_ request: PreviewAssetReadRequest) throws -> PreviewAssetReadResult {
        try Task.checkCancellation()
        guard !finished else { throw CancellationError() }
        try transport.send(ExportPDFMessage.asset(request.resolvedURL))
        switch try transport.receive(ExportPDFAsset.self) {
        case let .failure(error): throw error
        case let .image(url, bytes):
            guard bytes.count <= request.maximumByteCount else { throw PreviewAssetReadFailure.tooLarge }
            return PreviewAssetReadResult(
                requestID: request.requestID, coordinatedURL: url, bytes: bytes, access: request.access
            )
        }
    }

    func finish(_ message: ExportPDFMessage) throws {
        finished = true
        try transport.send(message)
    }

    func finish(_ artifact: ExportRenderArtifact, format: ExportRendererOutput, version: Int) throws {
        let count = artifact.data.count
        if let failure = format.sizeFailure(forByteCount: count) {
            return try finish(failure)
        }
        try finish(.ready(version: version, bytes: count, omissions: artifact.omittedImageCount,
                          shrunkPages: artifact.shrunkPages, timing: artifact.timing))
        try transport.output.write(contentsOf: artifact.data)
    }
}

@main
private enum PlainsongPDFRenderer {
    @MainActor static func main() {
        guard let channel = try? PDFChannel() else { exit(EXIT_FAILURE) }
        // Cover a parent crash or quit racing launch, even when the channel is idle during capture.
        let parent = getppid()
        guard parent > 1 else { exit(EXIT_FAILURE) }
        let monitor = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "app.plainsong.pdf-renderer.parent"))
        monitor.schedule(deadline: .now() + 1, repeating: .seconds(1))
        monitor.setEventHandler { @Sendable in
            if getppid() != parent { _exit(EXIT_FAILURE) }
        }
        monitor.resume()
        defer { monitor.cancel() }
        // LSBackgroundOnly is embedded in every renderer slice. Let WebKit
        // initialize AppKit when needed, after a valid request arrives.
        Task { @MainActor in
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
        case let .completed(renderID, version):
            let export = await controller.exportHTML(matchingRenderID: renderID)
            if case let .failed(reason, _, _) = export {
                return try await channel.finish(.renderFailed(reason))
            }
            let artifact: ExportRenderArtifact
            if request.output == .html, case let .ready(html, _, _) = export {
                artifact = ExportRenderArtifact(
                    data: Data(html.utf8), omittedImageCount: export.omittedImageCount, shrunkPages: [], timing: timing
                )
            } else {
                do {
                    let document = try await controller.captureExportPDF()
                    artifact = ExportRenderArtifact(
                        data: document.data, omittedImageCount: export.omittedImageCount,
                        shrunkPages: document.shrunkPages, timing: timing
                    )
                } catch let error as ExportPDFCaptureError {
                    return try await channel.finish(.captureFailed(error))
                } catch {
                    return try await channel.finish(.renderFailed("pdf-capture: \(error.localizedDescription)"))
                }
            }
            try await channel.finish(artifact, format: request.output, version: version)
        }
    }
}
