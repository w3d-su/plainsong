import Foundation
import MarkdownCore

struct PreviewRenderRequest {
    let change: DocumentTextChange
    let renderID: Int
    let baseDir: String?
    let assetRootID: String
}

struct PreviewRenderDispatch {
    var inFlightRenderID: Int?
    var pending: PreviewRenderRequest?
    var watchdogTask: Task<Void, Never>?
    var watchdogToken: UUID?
    var lastSent: PreviewRenderRequest?
    /// BUG-18 fix: bounded renderID -> sentUptime table so >2s renders completing after the
    /// watchdog fires still report accurate telemetry instead of being silently dropped.
    var sentUptimes: [Int: TimeInterval] = [:]
    var sentUptimeOrder: [Int] = []
    var inFlightSentUptime: TimeInterval? {
        inFlightRenderID.flatMap { sentUptimes[$0] }
    }

    mutating func recordSentUptime(_ uptime: TimeInterval, for renderID: Int) {
        sentUptimes[renderID] = uptime
        sentUptimeOrder.append(renderID)
        while sentUptimeOrder.count > 16 {
            let evicted = sentUptimeOrder.removeFirst()
            sentUptimes.removeValue(forKey: evicted)
        }
    }
}

struct PreviewRenderSubmission {
    struct Key: Equatable {
        let version: Int
        let fileKind: FileKind
        let fileURL: URL?
        let documentIdentifier: String?
        let workspaceAssetRootURL: URL?
        var theme: String
        var allowRemoteImages: Bool
        var lineBreaks: PreviewLineBreaks
    }

    weak var session: DocumentSession?
    let renderID: Int
    var key: Key
}

struct PreviewAssetContextCacheEntry {
    let fileURL: URL?
    let workspaceRootURL: URL?
    let context: PreviewAssetContext
}

extension PreviewController {
    func renderSubmission(
        _ change: DocumentTextChange, session: DocumentSession, renderID: Int
    ) -> PreviewRenderSubmission {
        PreviewRenderSubmission(session: session, renderID: renderID, key: renderSubmissionKey(change))
    }

    func isAlreadySubmitted(_ change: DocumentTextChange, session: DocumentSession) -> Bool {
        guard let last = lastSubmittedRender, last.session === session else { return false }
        return last.key == renderSubmissionKey(change)
    }

    private func renderSubmissionKey(_ change: DocumentTextChange) -> PreviewRenderSubmission.Key {
        PreviewRenderSubmission.Key(
            version: change.version, fileKind: change.fileKind, fileURL: change.fileURL,
            documentIdentifier: presentedDocumentIdentifier ?? change.fileURL?.standardizedFileURL.absoluteString,
            workspaceAssetRootURL: workspaceAssetRootURL,
            theme: theme, allowRemoteImages: allowRemoteImages, lineBreaks: lineBreaks
        )
    }

    func enqueueRender(_ request: PreviewRenderRequest) {
        renderDispatch.pending = request
        retryExhaustedRecoveryForNewRender()
        dispatchPendingRenderIfIdle()
    }

    func dispatchPendingRenderIfIdle() {
        guard isReady, !isInvalidated, renderDispatch.inFlightRenderID == nil,
              let request = renderDispatch.pending else { return }
        renderDispatch.pending = nil
        renderDispatch.inFlightRenderID = request.renderID
        renderDispatch.lastSent = request
        if renderTimingObserver != nil {
            renderDispatch.recordSentUptime(ProcessInfo.processInfo.systemUptime, for: request.renderID)
        }
        startRenderWatchdog(for: request.renderID)
        if lastSubmittedRender?.renderID == request.renderID {
            lastSubmittedRender?.key.theme = theme
            lastSubmittedRender?.key.allowRemoteImages = allowRemoteImages
            lastSubmittedRender?.key.lineBreaks = lineBreaks
        }
        let payload = RenderPayload(
            change: request.change, renderID: request.renderID, theme: theme,
            allowRemoteImages: allowRemoteImages, baseDir: request.baseDir,
            assetRootID: request.assetRootID, lineBreaks: lineBreaks
        )
        let rid = request.renderID
        send(.render(payload)) { [weak self] delivered in
            guard !delivered else { return }
            self?.renderDeliveryFailed(rid)
        }
    }

    func reportRenderTiming(_ payload: RenderCompletePayload) {
        guard let observer = renderTimingObserver,
              let sent = renderDispatch.sentUptimes.removeValue(forKey: payload.renderID)
        else { return }
        observer(PreviewRenderTiming(
            renderID: payload.renderID, version: payload.version,
            sentUptime: sent, completedUptime: ProcessInfo.processInfo.systemUptime
        ))
    }

    func renderDidSettle(_ renderID: Int) {
        guard let inFlight = renderDispatch.inFlightRenderID, renderID >= inFlight else { return }
        renderDispatch.inFlightRenderID = nil
        clearRenderWatchdog()
        dispatchPendingRenderIfIdle()
    }

    func resetRenderDispatch(keepingPending: Bool) {
        clearRenderWatchdog()
        let pending = keepingPending ? renderDispatch.pending : nil
        renderDispatch = PreviewRenderDispatch(pending: pending)
        lastSubmittedRender = nil
    }

    private func renderDeliveryFailed(_ renderID: Int) {
        if lastSubmittedRender?.renderID == renderID { lastSubmittedRender = nil }
        renderDispatch.sentUptimes.removeValue(forKey: renderID)
        renderDidSettle(renderID)
    }

    private func startRenderWatchdog(for renderID: Int) {
        clearRenderWatchdog()
        let timeout = renderWatchdogNanoseconds
        let task = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: timeout) } catch { return }
            self?.renderDidSettle(renderID)
        }
        renderDispatch.watchdogTask = task
        renderDispatch.watchdogToken = teardown.track(task)
    }

    private func clearRenderWatchdog() {
        renderDispatch.watchdogTask?.cancel()
        renderDispatch.watchdogTask = nil
        if let token = renderDispatch.watchdogToken {
            teardown.remove(token)
            renderDispatch.watchdogToken = nil
        }
    }

    func cachedAssetContext(fileURL: URL?) -> PreviewAssetContext {
        if let cached = assetContextCache,
           cached.fileURL == fileURL, cached.workspaceRootURL == workspaceAssetRootURL
        {
            return cached.context
        }
        let context = Self.assetContext(fileURL: fileURL, workspaceRootURL: workspaceAssetRootURL)
        assetContextCache = PreviewAssetContextCacheEntry(
            fileURL: fileURL, workspaceRootURL: workspaceAssetRootURL, context: context
        )
        return context
    }
}

// MARK: - Viewport & Document-Bound Scroll Delivery

public extension PreviewController {
    func setPresentedDocumentIdentifier(_ identifier: String?) {
        presentedDocumentIdentifier = identifier
        scrollDeliveryState.presentedDocumentDidChange(to: identifier)
    }

    func scrollToLine(
        _ line: Int,
        animated: Bool,
        documentIdentifier: String? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let payload = ScrollToLinePayload(line: line, animated: animated)
        guard let documentIdentifier else {
            if let completion { send(.scrollToLine(payload), completion: completion) } else {
                sendViewportScroll(payload)
            }
            return
        }
        viewportScrollQueue.pending = nil
        if let delivery = scrollDeliveryState.requestScroll(
            payload: payload, documentIdentifier: documentIdentifier, isReady: isReady, completion: completion
        ) {
            send(.scrollToLine(delivery.payload), completion: delivery.completion)
        }
    }

    internal func flushPendingScrollDeliveryIfReady() {
        guard let delivery = scrollDeliveryState.takeDeliverable(isReady: isReady) else { return }
        viewportScrollQueue.pending = nil
        send(.scrollToLine(delivery.payload), completion: delivery.completion)
    }

    private func sendViewportScroll(_ payload: ScrollToLinePayload) {
        guard !viewportScrollQueue.isInFlight else { viewportScrollQueue.pending = payload; return }
        viewportScrollQueue.isInFlight = true
        let gen = viewportScrollQueue.generation
        send(.scrollToLine(payload)) { [weak self] _ in self?.viewportScrollDidFinish(generation: gen) }
    }

    private func viewportScrollDidFinish(generation: UInt64) {
        guard viewportScrollQueue.generation == generation else { return }
        viewportScrollQueue.isInFlight = false
        guard let next = viewportScrollQueue.pending else { return }
        viewportScrollQueue.pending = nil
        sendViewportScroll(next)
    }
}

struct PreviewViewportScrollQueue {
    var isInFlight = false
    var pending: ScrollToLinePayload?
    var generation: UInt64 = 0

    mutating func reset() {
        isInFlight = false
        pending = nil
        generation &+= 1
    }
}

@MainActor
struct PreviewScrollDeliveryState {
    struct Delivery {
        let payload: ScrollToLinePayload
        let documentIdentifier: String
        var requiredRenderID: Int?
        let completion: (@MainActor (Bool) -> Void)?
    }

    private var pendingDelivery: Delivery?
    private var latestRequestedRenderID = -1
    private var latestRequestedDocumentIdentifier: String?
    private var latestCompletedRenderID = -1

    var completedRenderID: Int? {
        latestRequestedRenderID >= 0 && latestCompletedRenderID == latestRequestedRenderID
            ? latestCompletedRenderID : nil
    }

    mutating func presentedDocumentDidChange(to identifier: String?) {
        if let pending = pendingDelivery, pending.documentIdentifier != identifier { failPendingDelivery() }
    }

    mutating func registerRender(_ renderID: Int, documentIdentifier: String?) {
        latestRequestedRenderID = renderID
        latestRequestedDocumentIdentifier = documentIdentifier
        guard var pending = pendingDelivery else { return }
        guard pending.documentIdentifier == documentIdentifier else {
            if pending.requiredRenderID != nil { failPendingDelivery() }
            return
        }
        pending.requiredRenderID = renderID
        pendingDelivery = pending
    }

    mutating func recordRenderCompletion(_ renderID: Int) -> Bool {
        guard renderID >= latestRequestedRenderID else { return false }
        latestCompletedRenderID = max(latestCompletedRenderID, renderID)
        return true
    }

    mutating func requestScroll(
        payload: ScrollToLinePayload, documentIdentifier: String,
        isReady: Bool, completion: (@MainActor (Bool) -> Void)?
    ) -> Delivery? {
        failPendingDelivery()
        let delivery = Delivery(
            payload: payload, documentIdentifier: documentIdentifier,
            requiredRenderID: latestRequestedDocumentIdentifier == documentIdentifier ? latestRequestedRenderID : nil,
            completion: completion
        )
        guard !canDeliver(delivery, isReady: isReady) else { return delivery }
        pendingDelivery = delivery
        return nil
    }

    mutating func takeDeliverable(isReady: Bool) -> Delivery? {
        guard let pending = pendingDelivery, canDeliver(pending, isReady: isReady) else { return nil }
        pendingDelivery = nil
        return pending
    }

    mutating func failPendingDelivery() {
        guard let pending = pendingDelivery else { return }
        pendingDelivery = nil
        pending.completion?(false)
    }

    private func canDeliver(_ delivery: Delivery, isReady: Bool) -> Bool {
        guard isReady, let req = delivery.requiredRenderID,
              delivery.documentIdentifier == latestRequestedDocumentIdentifier,
              req == latestRequestedRenderID else { return false }
        return completedRenderID == req
    }
}
