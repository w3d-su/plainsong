import Foundation
import MarkdownCore
import os
import PreviewKit

final class ExportPDFWorker: Sendable {
    private static let deadlines = DispatchQueue(label: "app.plainsong.pdf-renderer.deadlines")
    private let io = DispatchQueue(label: "app.plainsong.pdf-renderer.io", qos: .userInitiated)
    private let process = Process()
    private let stopReason = OSAllocatedUnfairLock<ExportHTMLStopReason?>(initialState: nil)
    private let timeout: DispatchTimeInterval

    init(timeout: DispatchTimeInterval = .seconds(180)) {
        self.timeout = timeout
    }

    var isRunning: Bool {
        process.isRunning
    }

    func capture(_ change: DocumentTextChange, workspaceRootURL: URL?,
                 theme: String, lineBreaks: PreviewLineBreaks) async throws -> ExportPDFArtifact
    {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                io.async { [self] in
                    let location = PreviewController.exportAssetContext(
                        fileURL: change.fileURL,
                        workspaceRootURL: workspaceRootURL
                    )
                    let request = ExportPDFRequest(
                        text: change.text, version: change.version, fileKind: change.fileKind, fileURL: change.fileURL,
                        assets: location, theme: theme, lineBreaks: lineBreaks
                    )
                    let result = Result { try run(request) }
                    if let reason = stopReason.withLock({ $0 }) {
                        continuation.resume(throwing: reason)
                    } else {
                        continuation.resume(with: result)
                    }
                }
            }
        } onCancel: {
            self.stop()
        }
    }

    func stop(_ reason: ExportHTMLStopReason = .cancelled) {
        let first = stopReason.withLock { current in
            guard current == nil else { return false }
            current = reason
            return true
        }
        if first, process.isRunning { process.terminate() }
    }

    private func run(_ request: ExportPDFRequest) throws -> ExportPDFArtifact {
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "PlainsongPDFRenderer") else {
            throw CocoaError(.executableNotLoadable)
        }
        let input = Pipe()
        let output = Pipe()
        let channel = ExportPDFTransport(input: output.fileHandleForReading, output: input.fileHandleForWriting)
        guard fcntl(channel.output.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw CocoaError(.fileWriteUnknown)
        }
        process.executableURL = executable
        let home = NSHomeDirectory()
        process.environment = ["HOME": home, "CFFIXED_USER_HOME": home, "TMPDIR": NSTemporaryDirectory()]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        if let reason = stopReason.withLock({ $0 }) { throw reason }
        try process.run()
        let watchdog = DispatchWorkItem { [weak self] in self?.stop(.renderFailed(reason: "timeout")) }
        Self.deadlines.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer {
            watchdog.cancel()
            try? channel.output.close()
            try? channel.input.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        if let reason = stopReason.withLock({ $0 }) { throw reason }
        try channel.send(request)
        let artifact = try receive(on: channel, access: request.assets.makeExportAccess())
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return artifact
    }

    private func receive(
        on channel: ExportPDFTransport, access: PreviewAssetAccessContext?
    ) throws -> ExportPDFArtifact {
        while true {
            if let reason = stopReason.withLock({ $0 }) { throw reason }
            switch try channel.receive(ExportPDFMessage.self) {
            case let .asset(url):
                let asset = try? access.map { try PreviewController.exportAsset(at: url, within: $0) }
                try channel.send(ExportPDFAsset(url: asset?.url, data: asset?.data))
            case let .renderFailed(reason):
                throw ExportHTMLStopReason.renderFailed(reason: reason)
            case let .captureFailed(error):
                throw error
            case let .ready(bytes, omissions, pages, timing):
                guard bytes > 0, omissions >= 0 else { throw ExportPDFCaptureError.emptyDocument }
                let data = try channel.read(bytes)
                guard data.starts(with: "%PDF-".utf8), try channel.input.read(upToCount: 1) == nil else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                return ExportPDFArtifact(data: data, omittedImageCount: omissions, shrunkPages: pages, timing: timing)
            }
        }
    }
}
