import Foundation
import MarkdownCore
import SwiftUI
@preconcurrency import WebKit

#if os(macOS)
    public typealias PreviewPlatformView = NSView
    private typealias PreviewPlatformRepresentable = NSViewRepresentable
#else
    public typealias PreviewPlatformView = UIView
    private typealias PreviewPlatformRepresentable = UIViewRepresentable
#endif

public struct MarkdownPreviewWebView: PreviewPlatformRepresentable {
    private let controller: PreviewController

    #if os(macOS)
        private let undoTarget: (@MainActor (NSWindow) -> NSResponder?)?

        public init(controller: PreviewController, undoTarget: (@MainActor (NSWindow) -> NSResponder?)? = nil) {
            self.controller = controller
            self.undoTarget = undoTarget
        }

        public func makeNSView(context _: Context) -> PreviewWebHostView {
            let host = PreviewWebHostView(webView: controller.webView)
            host.undoTarget = undoTarget
            return host
        }

        public func updateNSView(_ view: PreviewWebHostView, context _: Context) {
            view.attach(webView: controller.webView)
            view.undoTarget = undoTarget
        }
    #else
        public init(controller: PreviewController) {
            self.controller = controller
        }

        public func makeUIView(context _: Context) -> PreviewWebHostView {
            .init(webView: controller.webView)
        }

        public func updateUIView(_ view: PreviewWebHostView, context _: Context) {
            view.attach(webView: controller.webView)
        }
    #endif
}

public final class PreviewWebHostView: PreviewPlatformView {
    private weak var hostedWebView: WKWebView?

    init(webView: WKWebView) {
        super.init(frame: .zero)
        #if os(macOS)
            wantsLayer = true
        #else
            backgroundColor = .clear
        #endif
        attach(webView: webView)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    #if os(macOS)
        fileprivate var undoTarget: (@MainActor (NSWindow) -> NSResponder?)?

        /// Leave validation, action titles and delivery to the same responder as in Source.
        override public func supplementalTarget(forAction action: Selector, sender: Any?) -> Any? {
            if action == Selector(("undo:")) || action == Selector(("redo:")),
               let window, window.isKeyWindow,
               let webView = hostedWebView, webView.superview === self,
               let focus = window.firstResponder as? NSView,
               focus === webView || focus.isDescendant(of: webView),
               let target = undoTarget?(window), target.responds(to: action)
            {
                return target
            }
            return super.supplementalTarget(forAction: action, sender: sender)
        }

        override public var isFlipped: Bool {
            true
        }

        override public func layout() {
            super.layout()
            hostedWebView?.frame = bounds
        }
    #else
        override public var intrinsicContentSize: CGSize {
            CGSize(width: 320, height: 240)
        }

        override public func layoutSubviews() {
            super.layoutSubviews()
            hostedWebView?.frame = bounds
        }
    #endif

    public func attach(webView: WKWebView) {
        guard hostedWebView !== webView || webView.superview !== self else { return }
        hostedWebView?.removeFromSuperview()
        hostedWebView = webView
        webView.removeFromSuperview()
        webView.frame = bounds
        #if os(macOS)
            webView.autoresizingMask = [.width, .height]
            addSubview(webView)
            needsLayout = true
        #else
            webView.translatesAutoresizingMaskIntoConstraints = true
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(webView)
            setNeedsLayout()
        #endif
    }
}

/// One render waiting to be sent. Theme, remote-image policy and line breaks are read when it
/// is sent, so a setting that changes while it waits is not undone by an older payload.
struct PreviewRenderRequest { let change: DocumentTextChange, renderID: Int, baseDir: String?, assetRootID: String }
struct PreviewAssetContextCacheEntry { let fileURL: URL?, workspaceRootURL: URL?, context: PreviewAssetContext }

/// Single-flight render dispatch (`docs/decisions/2026-10-22-preview-render-single-flight.md`).
///
/// JavaScript learns that a render is stale only after an `await`, so every render already
/// queued in WebKit runs the whole unified pipeline. Keeping one render in flight and
/// replacing the pending one collapses a backlog to the newest text.
struct PreviewRenderDispatch {
    var inFlightRenderID: Int?, pending: PreviewRenderRequest?, lastSent: PreviewRenderRequest?
    /// BUG-18: bounded renderID -> sentUptime table so >2s renders completing after watchdog still report telemetry.
    var sentUptimes: [Int: TimeInterval] = [:], sentUptimeOrder: [Int] = []
    /// When the in-flight render was handed to JavaScript (`ProcessInfo.systemUptime`).
    var inFlightSentUptime: TimeInterval? {
        inFlightRenderID.flatMap { sentUptimes[$0] }
    }

    mutating func recordSentUptime(_ uptime: TimeInterval, for renderID: Int) {
        sentUptimes[renderID] = uptime
        sentUptimeOrder.append(renderID)
        while sentUptimeOrder.count > 16 {
            sentUptimes.removeValue(forKey: sentUptimeOrder.removeFirst())
        }
    }
}

/// The presentation a session render last submitted. A repeat with the same key is
/// redundant: the DOM already shows (or is about to show) exactly this. The session is
/// held weakly and compared by identity, so a new session that reuses a released one's
/// address never matches.
struct PreviewRenderSubmission {
    struct Key: Equatable {
        let version: Int, fileKind: FileKind, fileURL: URL?, documentIdentifier: String?, workspaceAssetRootURL: URL?
        var theme: String, allowRemoteImages: Bool, lineBreaks: PreviewLineBreaks
    }

    weak var session: DocumentSession?
    let renderID: Int
    var key: Key
}

extension PreviewController {
    func renderSubmissionKey(_ change: DocumentTextChange) -> PreviewRenderSubmission.Key {
        .init(
            version: change.version, fileKind: change.fileKind, fileURL: change.fileURL,
            documentIdentifier: presentedDocumentIdentifier ?? change.fileURL?.standardizedFileURL.absoluteString,
            workspaceAssetRootURL: workspaceAssetRootURL, theme: theme,
            allowRemoteImages: allowRemoteImages, lineBreaks: lineBreaks
        )
    }

    /// Sends the pending render when the bridge is ready and nothing is in flight.
    func dispatchPendingRenderIfIdle() {
        guard isReady, !isInvalidated, renderDispatch.inFlightRenderID == nil,
              let req = renderDispatch.pending else { return }
        let rid = req.renderID
        renderDispatch.pending = nil
        renderDispatch.inFlightRenderID = rid
        renderDispatch.lastSent = req
        if renderTimingObserver != nil {
            renderDispatch.recordSentUptime(ProcessInfo.processInfo.systemUptime, for: rid)
        }
        let timeout = renderWatchdogNanoseconds
        setRenderWatchdog(Task { [weak self] in
            if await (try? Task.sleep(nanoseconds: timeout)) != nil { self?.renderDidSettle(rid) }
        })
        if lastSubmittedRender?.renderID == rid {
            lastSubmittedRender?.key.theme = theme
            lastSubmittedRender?.key.allowRemoteImages = allowRemoteImages
            lastSubmittedRender?.key.lineBreaks = lineBreaks
        }
        let payload = RenderPayload(
            change: req.change, renderID: rid, theme: theme, allowRemoteImages: allowRemoteImages,
            baseDir: req.baseDir, assetRootID: req.assetRootID, lineBreaks: lineBreaks
        )
        send(.render(payload)) { [weak self] ok in
            guard !ok, let self else { return }
            if lastSubmittedRender?.renderID == rid { lastSubmittedRender = nil }
            renderDispatch.sentUptimes.removeValue(forKey: rid)
            renderDidSettle(rid)
        }
    }

    /// Releases the in-flight slot for `renderID` (or anything older still marked in
    /// flight) and sends the pending render, if any.
    func renderDidSettle(_ renderID: Int) {
        guard let inFlight = renderDispatch.inFlightRenderID, renderID >= inFlight else { return }
        renderDispatch.inFlightRenderID = nil
        setRenderWatchdog(nil)
        dispatchPendingRenderIfIdle()
    }

    /// `keepingPending` is false on invalidation, and after a WebContent termination that the
    /// controller recovers from: there the caller has saved the newest request to submit again.
    func resetRenderDispatch(keepingPending: Bool) {
        setRenderWatchdog(nil)
        lastSubmittedRender = nil
        renderDispatch = PreviewRenderDispatch(pending: keepingPending ? renderDispatch.pending : nil)
    }

    private func setRenderWatchdog(_ task: Task<Void, Never>?) {
        watchdogLock.withLock {
            let old = $0
            $0 = task
            return old
        }?.cancel()
    }

    /// `assetContext(fileURL:workspaceRootURL:)` resolves symlinks on two URLs; every
    /// keystroke's render asked the same question, so the answer is kept per pair. The
    /// asset handler still checks containment and symlinks on every request (§7.1).
    func cachedAssetContext(fileURL: URL?) -> PreviewAssetContext {
        if let hit = assetContextCache, hit.fileURL == fileURL,
           hit.workspaceRootURL == workspaceAssetRootURL { return hit.context }
        let ctx = Self.assetContext(fileURL: fileURL, workspaceRootURL: workspaceAssetRootURL)
        assetContextCache = .init(fileURL: fileURL, workspaceRootURL: workspaceAssetRootURL, context: ctx)
        return ctx
    }
}

public extension PreviewController {
    func setPresentedDocumentIdentifier(_ identifier: String?) {
        presentedDocumentIdentifier = identifier
        if let pending = scrollDeliveryState.pendingDelivery, pending.documentIdentifier != identifier {
            scrollDeliveryState.failPendingDelivery()
        }
    }

    func scrollToLine(
        _ line: Int, animated: Bool, documentIdentifier: String? = nil, completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let payload = ScrollToLinePayload(line: line, animated: animated)
        guard let documentIdentifier else {
            guard let completion else {
                sendViewportScroll(payload)
                return
            }
            send(.scrollToLine(payload), completion: completion)
            return
        }
        scrollDeliveryState.viewportPending = nil
        if let delivery = scrollDeliveryState.requestScroll(
            payload: payload, documentIdentifier: documentIdentifier, isReady: isReady, completion: completion
        ) { send(.scrollToLine(delivery.payload), completion: delivery.completion) }
    }

    internal func flushPendingScrollDeliveryIfReady() {
        let state = scrollDeliveryState
        guard let pending = state.pendingDelivery, state.canDeliver(pending, isReady: isReady) else { return }
        scrollDeliveryState.pendingDelivery = nil
        scrollDeliveryState.viewportPending = nil
        send(.scrollToLine(pending.payload), completion: pending.completion)
    }

    private func sendViewportScroll(_ payload: ScrollToLinePayload) {
        guard !scrollDeliveryState.viewportInFlight else {
            scrollDeliveryState.viewportPending = payload
            return
        }
        scrollDeliveryState.viewportInFlight = true
        let gen = scrollDeliveryState.viewportGeneration
        send(.scrollToLine(payload)) { [weak self] _ in
            guard let self, scrollDeliveryState.viewportGeneration == gen else { return }
            scrollDeliveryState.viewportInFlight = false
            if let next = scrollDeliveryState.viewportPending {
                scrollDeliveryState.viewportPending = nil
                sendViewportScroll(next)
            }
        }
    }
}

@MainActor
struct PreviewScrollDeliveryState {
    struct Delivery {
        let payload: ScrollToLinePayload, documentIdentifier: String
        var requiredRenderID: Int?
        let completion: (@MainActor (Bool) -> Void)?
    }

    var viewportInFlight = false, viewportPending: ScrollToLinePayload?, viewportGeneration: UInt64 = 0
    var pendingDelivery: Delivery?
    private var requestedRenderID = -1, requestedDocID: String?, completedID = -1

    /// Swift 6.1 makes the implicit initializer private, because some properties are.
    init(viewportGeneration: UInt64 = 0) {
        self.viewportGeneration = viewportGeneration
    }

    /// One shared barrier for export and scroll; a newer submitted render invalidates it.
    var completedRenderID: Int? {
        requestedRenderID >= 0 && completedID == requestedRenderID ? completedID : nil
    }

    mutating func registerRender(_ renderID: Int, documentIdentifier: String?) {
        requestedRenderID = renderID
        requestedDocID = documentIdentifier
        guard var pending = pendingDelivery else { return }
        guard pending.documentIdentifier == documentIdentifier else {
            if pending.requiredRenderID != nil { failPendingDelivery() }
            return
        }
        pending.requiredRenderID = renderID
        pendingDelivery = pending
    }

    mutating func recordRenderCompletion(_ renderID: Int) -> Bool {
        guard renderID >= requestedRenderID else { return false }
        completedID = max(completedID, renderID)
        return true
    }

    mutating func requestScroll(
        payload: ScrollToLinePayload, documentIdentifier: String, isReady: Bool,
        completion: (@MainActor (Bool) -> Void)?
    ) -> Delivery? {
        failPendingDelivery()
        let reqID = requestedDocID == documentIdentifier ? requestedRenderID : nil
        let delivery = Delivery(
            payload: payload, documentIdentifier: documentIdentifier, requiredRenderID: reqID, completion: completion
        )
        guard !canDeliver(delivery, isReady: isReady) else { return delivery }
        pendingDelivery = delivery
        return nil
    }

    mutating func failPendingDelivery() {
        guard let pending = pendingDelivery else { return }
        pendingDelivery = nil
        pending.completion?(false)
    }

    func canDeliver(_ delivery: Delivery, isReady: Bool) -> Bool {
        isReady && delivery.requiredRenderID != nil && delivery.requiredRenderID == requestedRenderID
            && delivery.documentIdentifier == requestedDocID && completedRenderID == delivery.requiredRenderID
    }
}
