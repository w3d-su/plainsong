import Foundation
import MarkdownCore
import os
import PreviewKit

/// A worker owns one PlainsongPDFRenderer launch. HTML returns at its export barrier.
/// PDF continues through capture. Only the I/O queue configures and starts the process.
/// Publish it under the lock *after* run returns, so cancelling a slow launch never
/// blocks the editor or touches a partially configured Process.
final class ExportPDFWorker: Sendable {
    private struct State {
        var process: Process?
        var stopReason: ExportHTMLStopReason?
        var terminating = false
        /// Set while the I/O queue waits for an image read. A stop signals it.
        var fileWait: DispatchSemaphore?
    }

    private static let deadlines = DispatchQueue(label: "app.plainsong.pdf-renderer.deadlines")
    private let io = DispatchQueue(label: "app.plainsong.pdf-renderer.io", qos: .userInitiated)
    /// One queue per worker. A read left behind by a stalled export never holds up the next one.
    private let files = DispatchQueue(label: "app.plainsong.pdf-renderer.files", qos: .userInitiated)
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let rendererExit: ExportRendererExit
    private let timeout: DispatchTimeInterval
    private let requestExit: @Sendable (Process) -> Void
    private let readTimeout: DispatchTimeInterval
    private let loadAsset: @Sendable (URL, PreviewAssetAccessContext) throws -> (url: URL, data: Data)

    /// The renderer starts its own 15-second export timer before it asks for an image, so a read
    /// that reaches `readTimeout` belongs to an export that has already failed.
    init(timeout: DispatchTimeInterval = .seconds(180),
         rendererExit: ExportRendererExit = ExportRendererExit(),
         requestExit: @escaping @Sendable (Process) -> Void = { $0.terminate() },
         readTimeout: DispatchTimeInterval = .seconds(15),
         loadAsset: @escaping @Sendable (URL, PreviewAssetAccessContext) throws -> (url: URL, data: Data) = {
             try PreviewController.exportAsset(at: $0, within: $1)
         })
    {
        self.rendererExit = rendererExit
        self.timeout = timeout
        self.requestExit = requestExit
        self.readTimeout = readTimeout
        self.loadAsset = loadAsset
    }

    var isRunning: Bool {
        state.withLock { $0.process?.isRunning == true }
    }

    var stopReason: ExportHTMLStopReason? {
        state.withLock { $0.stopReason }
    }

    func capture(_ change: DocumentTextChange, workspaceRootURL: URL?,
                 theme: String, lineBreaks: PreviewLineBreaks,
                 output: ExportRendererOutput = .pdf) async throws -> ExportRenderArtifact
    {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                io.async { [self] in
                    let edits = rendererExit.observeEdits()
                    defer { NotificationCenter.default.removeObserver(edits) }
                    let location = PreviewController.exportAssetContext(
                        fileURL: change.fileURL,
                        workspaceRootURL: workspaceRootURL
                    )
                    let request = ExportPDFRequest(
                        output: output, text: change.text, version: change.version, fileKind: change.fileKind,
                        fileURL: change.fileURL,
                        assets: location, theme: theme, lineBreaks: lineBreaks
                    )
                    let result = Result { try run(request) }
                    if let reason = stopReason {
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
        recordStop(reason)
        rendererExit.cancel()
        terminate()
    }

    /// The app's run loop may stop before the normal grace period elapses.
    func stopForTermination() {
        recordStop(.cancelled)
        rendererExit.cancel()
        forceExit()
    }

    /// The main thread calls this, so it only wakes the waiting queue. It never waits for the read.
    private func recordStop(_ reason: ExportHTMLStopReason) {
        state.withLock { state in
            state.stopReason = state.stopReason ?? reason
            state.fileWait?.signal()
        }
    }

    private func terminate() {
        // Claim the single exit request under the lock, but make it after releasing the
        // lock: `requestExit` is arbitrary code, and the main thread reads this state.
        let claimed = state.withLock { state -> Process? in
            guard !state.terminating, let process = state.process, process.isRunning else { return nil }
            state.terminating = true
            return process
        }
        guard let claimed else { return }
        // Arm the escalation first, so a request that never returns cannot disarm it.
        Self.deadlines.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
            self?.forceExit()
        }
        requestExit(claimed)
    }

    private func forceExit() {
        state.withLock { state in
            guard let process = state.process, process.isRunning else { return }
            kill(process.processIdentifier, SIGKILL)
        }
    }

    private func run(_ request: ExportPDFRequest) throws -> ExportRenderArtifact {
        guard let executable = Bundle.main.url(forAuxiliaryExecutable: "PlainsongPDFRenderer") else {
            throw CocoaError(.executableNotLoadable)
        }
        let process = Process()
        process.executableURL = executable
        return try run(request, with: process)
    }

    private func launch(_ process: Process) throws -> DispatchGroup {
        let exited = DispatchGroup()
        exited.enter()
        process.terminationHandler = { _ in exited.leave() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            exited.leave()
            throw error
        }
        return exited
    }

    /// Run on the worker's blocking I/O queue. Tests can supply a process that
    /// exits without a protocol reply to exercise the real pipe and exit race.
    func run(_ request: ExportPDFRequest, with process: Process) throws -> ExportRenderArtifact {
        let input = Pipe()
        let output = Pipe()
        let channel = ExportPDFTransport(input: output.fileHandleForReading, output: input.fileHandleForWriting)
        guard fcntl(channel.output.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw CocoaError(.fileWriteUnknown)
        }
        let home = NSHomeDirectory()
        process.environment = ["HOME": home, "CFFIXED_USER_HOME": home, "TMPDIR": NSTemporaryDirectory()]
        process.standardInput = input
        process.standardOutput = output
        // Do not retain WebKit stderr, which can contain document URLs. Log
        // only the process exit status or signal after its handler has run.
        process.standardError = FileHandle.nullDevice
        if let stopReason { throw stopReason }
        let exited = try launch(process)
        state.withLock { $0.process = process }
        // Bound the whole child, in addition to the initial render and per-piece limits.
        let watchdog = DispatchWorkItem { [weak self] in self?.stop(.renderFailed(reason: "renderer-deadline")) }
        Self.deadlines.asyncAfter(deadline: .now() + timeout, execute: watchdog)
        defer {
            watchdog.cancel()
            try? channel.output.close()
            try? channel.input.close()
            terminate()
            if exited.wait(timeout: .now() + .seconds(1)) == .timedOut { forceExit() }
            state.withLock { $0.process = nil }
        }
        if let stopReason { throw stopReason }
        let artifact: ExportRenderArtifact
        do {
            do {
                try channel.send(request)
            } catch CocoaError.fileReadTooLarge {
                throw ExportHTMLStopReason.renderFailed(reason: "request-too-large")
            }
            artifact = try receive(
                on: channel, access: request.assets.makeExportAccess(), version: request.version, format: request.output
            )
        } catch let failure as ExportPDFStreamError {
            // EOF can arrive before Foundation publishes terminationReason.
            // Let the process exit before the cleanup defer sends any signal.
            try? channel.output.close()
            try requireSuccessfulExit(process, exited: exited)
            switch failure {
            case .unexpectedEOF: throw CocoaError(.fileReadCorruptFile)
            case let .writeFailed(error): throw error
            }
        }
        // The renderer has closed its response after the complete artifact. Verify that
        // no trailing response bytes remain before releasing the request pipe.
        try channel.requireEOF()
        // When the editor has a stable typing interval, release the child just after the next
        // character notification to avoid overlapping STTextView's pointer call.
        if rendererExit.arm() { rendererExit.waitForEdit() }
        try channel.output.close()
        try requireSuccessfulExit(process, exited: exited)
        return artifact
    }

    private func requireSuccessfulExit(_ process: Process, exited: DispatchGroup) throws {
        if let stopReason { throw stopReason }
        guard exited.wait(timeout: .now() + .seconds(5)) == .success else {
            throw ExportHTMLStopReason.renderFailed(reason: "renderer-exit-timeout")
        }
        if let stopReason { throw stopReason }
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            let kind = process.terminationReason == .uncaughtSignal ? "signal" : "status"
            let reason = "renderer-exited(\(kind)=\(process.terminationStatus))"
            Logger(subsystem: "app.plainsong.editor", category: "export").error("\(reason, privacy: .public)")
            throw ExportHTMLStopReason.renderFailed(reason: reason)
        }
    }

    func receive(
        on channel: ExportPDFTransport,
        access: PreviewAssetAccessContext?,
        version: Int,
        format: ExportRendererOutput = .pdf
    ) throws -> ExportRenderArtifact {
        var budget = ExportPDFAssetBudget()
        while true {
            let message = try channel.receive(ExportPDFMessage.self)
            if let stopReason { throw stopReason }
            switch message {
            case let .asset(url):
                try autoreleasepool {
                    try channel.send(budget.read(url, access: access, load: readAsset))
                }
            case let .renderFailed(reason):
                throw ExportHTMLStopReason.renderFailed(reason: reason)
            case let .captureFailed(error):
                guard format == .pdf else { throw CocoaError(.fileReadCorruptFile) }
                throw error
            case let .ready(completedVersion, bytes, omissions, pages, timing):
                guard completedVersion == version else { throw CocoaError(.fileReadCorruptFile) }
                guard bytes != 0 else { throw format.emptyArtifactFailure }
                return try channel.receiveArtifact(
                    for: format,
                    bytes: bytes,
                    omissions: omissions,
                    pages: pages,
                    timing: timing?.version == version ? timing : nil
                )
            }
        }
    }

    /// Nothing can interrupt an open or a read inside the kernel, for example on a volume that
    /// stopped answering. Read on `files`, and wait here only for the bytes, a stop or the limit.
    private func readAsset(_ url: URL, _ access: PreviewAssetAccessContext) throws -> (url: URL, data: Data) {
        let wait = DispatchSemaphore(value: 0)
        // Check and publish under one lock, so every later stop finds the semaphore. Its signal
        // counts even if it comes before the wait below.
        try state.withLock { state in
            if let reason = state.stopReason { throw reason }
            state.fileWait = wait
        }
        let delivery = OSAllocatedUnfairLock<Result<(url: URL, data: Data), any Error>?>(initialState: nil)
        // Do not capture self. After an abandoned wait only this block holds the result, so
        // late bytes are freed as soon as the read returns.
        files.async { [loadAsset] in
            let result = autoreleasepool { Result { try loadAsset(url, access) } }
            delivery.withLock { $0 = result }
            wait.signal()
        }
        _ = wait.wait(timeout: .now() + readTimeout)
        let stopped = state.withLock { state in
            state.fileWait = nil
            return state.stopReason
        }
        if let stopped { throw stopped }
        guard let result = delivery.withLock({ $0 }) else {
            throw ExportHTMLStopReason.renderFailed(reason: "timeout")
        }
        return try result.get()
    }
}

extension ExportRendererOutput {
    var emptyArtifactFailure: ExportHTMLStopReason {
        switch self {
        case .html: .renderFailed(reason: "empty-html")
        case .pdf: .captureFailed(.emptyDocument)
        }
    }
}

/// Discovery normally requests each raster once. Still charge every transfer
/// independently of the renderer and PreviewKit's distinct-image embed budget.
struct ExportPDFAssetBudget {
    private var requests = 8192
    private var remainingBytes: Int

    init(remainingBytes: Int = 256 * 1024 * 1024) {
        self.remainingBytes = remainingBytes
    }

    mutating func read(
        _ url: URL,
        access: PreviewAssetAccessContext?,
        load: (URL, PreviewAssetAccessContext) throws -> (url: URL, data: Data) = {
            try PreviewController.exportAsset(at: $0, within: $1)
        }
    ) throws -> ExportPDFAsset {
        guard requests > 0 else { throw ExportHTMLStopReason.imageRequestLimit }
        requests -= 1
        guard let access else { return .failure(.unavailable) }
        let asset: (url: URL, data: Data)
        do {
            asset = try load(url, access)
        } catch let failure as PreviewAssetReadFailure {
            return .failure(failure)
        } catch let stop as ExportHTMLStopReason {
            // The export ended while it waited. This is not a missing image.
            throw stop
        } catch {
            return .failure(.providerFailed)
        }
        guard asset.data.count <= remainingBytes else { throw ExportHTMLStopReason.imageTransferLimit }
        remainingBytes -= asset.data.count
        return .image(asset.url, asset.data)
    }
}
