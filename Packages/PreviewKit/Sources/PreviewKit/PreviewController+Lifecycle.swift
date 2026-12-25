import Foundation
import MarkdownCore
import os
@preconcurrency import WebKit
#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

public enum PreviewKitInfo {
    public static let version = "0.1.0"
}

public struct PreviewRenderTiming: Sendable, Equatable {
    public let renderID: Int
    public let version: Int
    public let sentUptime: TimeInterval
    public let completedUptime: TimeInterval
    public var duration: TimeInterval {
        completedUptime - sentUptime
    }

    public init(renderID: Int, version: Int, sentUptime: TimeInterval, completedUptime: TimeInterval) {
        self.renderID = renderID; self.version = version
        self.sentUptime = sentUptime; self.completedUptime = completedUptime
    }
}

/// Nonisolated task registry so `PreviewController.deinit` cancels pending background/timeout
/// work cleanly under Swift 6 strict concurrency (BUG-10).
final class PreviewTeardownBag: Sendable {
    private let tasks = OSAllocatedUnfairLock(initialState: [UUID: Task<Void, Never>]())

    @discardableResult
    func track(_ task: Task<Void, Never>) -> UUID {
        let token = UUID()
        tasks.withLock { $0[token] = task }
        return token
    }

    func remove(_ token: UUID) {
        tasks.withLock { _ = $0.removeValue(forKey: token) }
    }

    func cancelAll() {
        let all = tasks.withLock { state -> [Task<Void, Never>] in
            let values = Array(state.values)
            state.removeAll()
            return values
        }
        all.forEach { $0.cancel() }
    }
}

/// Shared timeout + task-cancellation continuation state machine for export render, HTML export,
/// and PDF piece capture. First resolution wins; timeout task is cancelled on settlement.
@MainActor
final class CancellableTimeoutWaiter<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Never>?
    private var timeoutTask: Task<Void, Never>?

    init(
        continuation: CheckedContinuation<Value, Never>,
        timeoutNanoseconds: UInt64? = nil,
        onTimeout: (@MainActor () -> Value)? = nil
    ) {
        self.continuation = continuation
        if let timeoutNanoseconds, let onTimeout {
            timeoutTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: timeoutNanoseconds) } catch { return }
                self?.resolve(onTimeout())
            }
        }
    }

    func resolve(_ value: Value) {
        guard let cont = continuation else { return }
        continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        cont.resume(returning: value)
    }
}

enum PreviewPlatform {
    static let transparentPageThemes: Set<String> = ["glacier-glass", "dusk-glass", "frosted-glass"]

    @MainActor
    static func configureTransparentBackground(_ webView: WKWebView) {
        #if os(macOS)
            webView.underPageBackgroundColor = .clear
            webView.wantsLayer = true
            webView.layer?.backgroundColor = NSColor.clear.cgColor
        #else
            webView.isOpaque = false
            webView.backgroundColor = .clear
            webView.scrollView.backgroundColor = .clear
            webView.underPageBackgroundColor = .clear
        #endif
    }

    @MainActor
    static func setDrawsBaseBackground(_ draws: Bool, in webView: WKWebView) {
        #if os(macOS)
            guard webView.responds(to: NSSelectorFromString("_setDrawsBackground:")) else { return }
            webView.setValue(draws, forKey: "drawsBackground")
        #endif
    }

    @MainActor
    static func openExternalURL(_ url: URL) {
        #if os(macOS)
            NSWorkspace.shared.open(url)
        #else
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        #endif
    }
}

// MARK: - Initial Readiness Watchdog & WebContent Recovery

@MainActor
struct PreviewInitialReadiness {
    typealias Cancellation = @MainActor () -> Void
    typealias Scheduler = @MainActor (UInt64, @escaping @MainActor () -> Void) -> Cancellation

    static let timeoutNanoseconds: UInt64 = 2_500_000_000
    #if os(iOS)
        static let retriesSilentInitialLoadByDefault = true
    #else
        static let retriesSilentInitialLoadByDefault = false
    #endif
    var epoch: UUID?
    var cancellation: Cancellation?
    var isFinished = false
    var requiresRetryProbe = false

    mutating func finish() {
        isFinished = true
        epoch = nil
        let cancel = cancellation
        cancellation = nil
        cancel?()
    }

    static func schedule(after delay: UInt64, fire: @escaping @MainActor () -> Void) -> Cancellation {
        let task = Task { @MainActor in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            fire()
        }
        return { task.cancel() }
    }
}

extension PreviewController {
    static let maximumConsecutiveRecoveries = 3

    func startInitialReadinessWatchdog() {
        guard retriesSilentInitialLoad, !initialReadiness.isFinished, initialReadiness.epoch == nil else { return }
        let epoch = UUID()
        initialReadiness.epoch = epoch
        let cancel = initialReadinessScheduler(PreviewInitialReadiness.timeoutNanoseconds) { [weak self] in
            self?.initialReadinessTimedOut(epoch: epoch)
        }
        if initialReadiness.epoch == epoch { initialReadiness.cancellation = cancel } else { cancel() }
    }

    func finishInitialReadinessWatchdog() {
        initialReadiness.finish()
    }

    private func initialReadinessTimedOut(epoch: UUID) {
        guard initialReadiness.epoch == epoch else { return }
        finishInitialReadinessWatchdog()
        guard !isInvalidated, !isReady, !webContentProcessTerminated,
              renderDispatch.inFlightRenderID == nil, renderDispatch.lastSent == nil,
              pendingHTMLExport == nil else { return }
        initialReadiness.requiresRetryProbe = true
        resetRenderDispatch(keepingPending: true)
        loadPreviewPage(stoppingCurrentLoad: true)
    }

    func recoverFromWebContentTermination(resubmitting request: PreviewRenderRequest?) {
        guard recoversFromWebContentTermination, !isInvalidated else { return }
        consecutiveWebContentTerminations += 1
        guard consecutiveWebContentTerminations <= Self.maximumConsecutiveRecoveries else { return }
        if let request { resubmitRender(request) }
        reloadPreviewPageAfterTermination()
    }

    func noteRenderCompletedForRecovery() {
        consecutiveWebContentTerminations = 0
    }

    func retryExhaustedRecoveryForNewRender() {
        guard recoversFromWebContentTermination, webContentProcessTerminated, !isInvalidated,
              consecutiveWebContentTerminations > Self.maximumConsecutiveRecoveries
        else { return }
        consecutiveWebContentTerminations = Self.maximumConsecutiveRecoveries
        reloadPreviewPageAfterTermination()
    }

    /// Completion-handler bridge avoiding mixed Swift-5/6 async `evaluateJavaScript` thunk crashes.
    func evaluateJavaScriptReply(_ script: String) async throws -> Any? {
        let reply = JavaScriptReplyBox()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            webView.evaluateJavaScript(script, completionHandler: { result, error in
                if let error { cont.resume(throwing: error) } else { reply.value = result; cont.resume() }
            })
        }
        return reply.value
    }
}

@MainActor
private final class JavaScriptReplyBox { var value: Any? }

// MARK: - iOS Preview Contracts & Event Hub

extension PreviewController: IOSPreviewControlling, PreviewAssetAccessChecking {
    public func render(
        _ snapshot: DocumentSnapshot,
        identity: IOSDocumentIdentity,
        assetAccess: PreviewAssetAccessContext?
    ) {
        prepareIOSRender(snapshot, identity: identity, assetAccess: assetAccess)
    }

    public func setRemoteImagesAllowed(_ allowed: Bool) {
        setAllowsRemoteImages(allowed)
    }

    public func scrollToLine(_ line: Int) {
        scrollToLine(line, animated: false)
    }

    public func isCurrent(_ context: PreviewAssetAccessContext) -> Bool {
        assetSchemeHandler.isCurrent(context)
    }

    public func observe(_ handler: @escaping @MainActor (IOSPreviewEvent) -> Void) -> any IOSObservation {
        let observation = eventHub.add(handler)
        if remoteImageNetworkUnavailable { handler(.contentRuleUnavailable) }
        return observation
    }

    func emitPreviewEvent(_ event: IOSPreviewEvent) {
        guard !isInvalidated else { return }
        eventHub.emit(event)
    }

    nonisolated static func assetContext(fileURL: URL?, workspaceRootURL: URL?) -> PreviewAssetContext {
        guard let fileURL = fileURL?.standardizedFileURL else {
            return PreviewAssetContext(allowedRoot: workspaceRootURL?.standardizedFileURL, baseDir: nil)
        }
        guard let root = workspaceRootURL?.standardizedFileURL else {
            return PreviewAssetContext(
                allowedRoot: fileURL.deletingLastPathComponent().standardizedFileURL,
                baseDir: nil
            )
        }
        let rootPath = AssetContainment.directoryPath(root.resolvingSymlinksInPath())
        let candidatePath = fileURL.resolvingSymlinksInPath().path(percentEncoded: false)
        guard AssetContainment.isContained(path: candidatePath, within: rootPath) else {
            return PreviewAssetContext(
                allowedRoot: fileURL.deletingLastPathComponent().standardizedFileURL,
                baseDir: nil
            )
        }
        return PreviewAssetContext(
            allowedRoot: root,
            baseDir: AssetContainment.pathRelative(of: fileURL.deletingLastPathComponent(), to: root)
        )
    }

    nonisolated static func grantedAssetContext(
        fileURL: URL?,
        access: PreviewAssetAccessContext?
    ) -> PreviewAssetContext {
        guard let access else { return PreviewAssetContext(allowedRoot: nil, baseDir: nil) }
        guard let fileURL = fileURL?.standardizedFileURL else {
            return PreviewAssetContext(allowedRoot: access.allowedRoot, baseDir: nil)
        }
        return PreviewAssetContext(
            allowedRoot: access.allowedRoot,
            baseDir: AssetContainment.pathRelative(of: fileURL.deletingLastPathComponent(), to: access.allowedRoot)
        )
    }
}

@MainActor
final class PreviewEventObservation: IOSObservation {
    private var handler: (@MainActor (IOSPreviewEvent) -> Void)?
    var onCancel: (@MainActor () -> Void)?

    init(_ handler: @escaping @MainActor (IOSPreviewEvent) -> Void) {
        self.handler = handler
    }

    func emit(_ event: IOSPreviewEvent) {
        handler?(event)
    }

    func cancel() {
        handler = nil; onCancel?(); onCancel = nil
    }
}

@MainActor
final class PreviewEventHub {
    private var observations: [ObjectIdentifier: PreviewEventObservation] = [:]
    private var invalidated = false
    var observationCount: Int {
        observations.count
    }

    func add(_ handler: @escaping @MainActor (IOSPreviewEvent) -> Void) -> PreviewEventObservation {
        let obs = PreviewEventObservation(handler)
        guard !invalidated else { obs.cancel(); return obs }
        let key = ObjectIdentifier(obs)
        observations[key] = obs
        obs.onCancel = { [weak self] in self?.observations.removeValue(forKey: key) }
        return obs
    }

    func emit(_ event: IOSPreviewEvent) {
        observations.values.forEach { $0.emit(event) }
    }

    func invalidate() {
        invalidated = true
        let pending = Array(observations.values)
        observations.removeAll()
        pending.forEach { $0.cancel() }
    }
}
