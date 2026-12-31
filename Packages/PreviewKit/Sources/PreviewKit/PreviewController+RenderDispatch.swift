import Foundation
import MarkdownCore
@preconcurrency import WebKit

/// One render waiting to be sent. Theme, remote-image policy and line breaks are read when it
/// is sent, so a setting that changes while it waits is not undone by an older payload.
struct PreviewRenderRequest {
    let change: DocumentTextChange
    let renderID: Int
    let baseDir: String?
    let assetRootID: String
    let isExport: Bool
}

/// Single-flight render dispatch (`docs/decisions/2026-10-22-preview-render-single-flight.md`).
///
/// JavaScript learns that a render is stale only after an `await`, so every render already
/// queued in WebKit runs the whole unified pipeline. Keeping one render in flight and
/// replacing the pending one collapses a backlog to the newest text.
struct PreviewRenderDispatch {
    var inFlightRenderID: Int?
    var pending: PreviewRenderRequest?
    var watchdogTask: Task<Void, Never>?
    /// The newest render handed to JavaScript, kept after it completes: the page shows it,
    /// so a reloaded page after a WebContent termination needs it again.
    var lastSent: PreviewRenderRequest?
    /// When the in-flight render was handed to JavaScript (`ProcessInfo.systemUptime`).
    var inFlightSentUptime: TimeInterval?
}

/// The presentation a session render last submitted. A repeat with the same key is
/// redundant: the DOM already shows (or is about to show) exactly this. The session is
/// held weakly and compared by identity, so a new session that reuses a released one's
/// address never matches.
struct PreviewRenderSubmission {
    struct Key: Equatable {
        let version: Int
        let fileKind: FileKind
        let fileURL: URL?
        let documentIdentifier: String?
        let workspaceAssetRootURL: URL?
        /// The settings a render reads when it is sent, which may be later than its submission.
        var theme: String
        var allowRemoteImages: Bool
        var lineBreaks: PreviewLineBreaks
    }

    weak var session: DocumentSession?
    let renderID: Int
    var key: Key
}

extension PreviewController {
    func renderSubmission(
        _ change: DocumentTextChange,
        session: DocumentSession,
        renderID: Int
    ) -> PreviewRenderSubmission {
        PreviewRenderSubmission(session: session, renderID: renderID, key: renderSubmissionKey(change))
    }

    func isAlreadySubmitted(_ change: DocumentTextChange, session: DocumentSession) -> Bool {
        guard let lastSubmittedRender, lastSubmittedRender.session === session else { return false }
        return lastSubmittedRender.key == renderSubmissionKey(change)
    }

    private func renderSubmissionKey(_ change: DocumentTextChange) -> PreviewRenderSubmission.Key {
        PreviewRenderSubmission.Key(
            version: change.version,
            fileKind: change.fileKind,
            fileURL: change.fileURL,
            documentIdentifier: presentedDocumentIdentifier
                ?? change.fileURL?.standardizedFileURL.absoluteString,
            workspaceAssetRootURL: workspaceAssetRootURL,
            theme: theme,
            allowRemoteImages: allowRemoteImages,
            lineBreaks: lineBreaks
        )
    }

    /// The newest request replaces any older one still waiting; it is sent at once when the
    /// bridge is ready and nothing is in flight.
    func enqueueRender(_ request: PreviewRenderRequest) {
        renderDispatch.pending = request
        retryExhaustedRecoveryForNewRender()
        dispatchPendingRenderIfIdle()
    }

    /// Sends the pending render when the bridge is ready and nothing is in flight.
    func dispatchPendingRenderIfIdle() {
        guard isReady, !isInvalidated, renderDispatch.inFlightRenderID == nil,
              let request = renderDispatch.pending
        else { return }
        renderDispatch.pending = nil
        renderDispatch.inFlightRenderID = request.renderID
        renderDispatch.lastSent = request
        renderDispatch.inFlightSentUptime = renderTimingObserver.map { _ in ProcessInfo.processInfo.systemUptime }
        startRenderWatchdog(for: request.renderID)
        recordSentSettings(for: request.renderID)

        let payload = RenderPayload(
            change: request.change,
            renderID: request.renderID,
            theme: theme,
            allowRemoteImages: allowRemoteImages,
            baseDir: request.baseDir,
            assetRootID: request.assetRootID,
            lineBreaks: lineBreaks,
            isExport: request.isExport
        )
        let renderID = request.renderID
        sendRender(payload) { [weak self] delivered in
            guard !delivered else { return }
            self?.renderDeliveryFailed(renderID)
        }
    }

    /// Reports the in-flight render's time in JavaScript. A completion for any other render
    /// (a stale one, or one sent before the observer was set) reports nothing.
    func reportRenderTiming(_ payload: RenderCompletePayload) {
        guard let renderTimingObserver, let sent = renderDispatch.inFlightSentUptime,
              renderDispatch.inFlightRenderID == payload.renderID
        else { return }
        renderTimingObserver(PreviewRenderTiming(
            renderID: payload.renderID,
            version: payload.version,
            sentUptime: sent,
            completedUptime: ProcessInfo.processInfo.systemUptime
        ))
    }

    /// Releases the in-flight slot for `renderID` (or anything older still marked in
    /// flight) and sends the pending render, if any.
    func renderDidSettle(_ renderID: Int) {
        guard let inFlightRenderID = renderDispatch.inFlightRenderID,
              renderID >= inFlightRenderID
        else { return }
        renderDispatch.inFlightRenderID = nil
        renderDispatch.inFlightSentUptime = nil
        renderDispatch.watchdogTask?.cancel()
        renderDispatch.watchdogTask = nil
        dispatchPendingRenderIfIdle()
    }

    /// `keepingPending` is false only on invalidation; a terminated WebContent process
    /// keeps the newest request so a reloaded page can still show it.
    func resetRenderDispatch(keepingPending: Bool) {
        renderDispatch.watchdogTask?.cancel()
        let pending = keepingPending ? renderDispatch.pending : nil
        renderDispatch = PreviewRenderDispatch(pending: pending)
        lastSubmittedRender = nil
    }

    /// A pending render reads the settings when it is sent. Line breaks change the rendered
    /// HTML and send no message of their own, so a submission still holding the values from
    /// when it was queued would match a later render for settings the DOM no longer shows.
    private func recordSentSettings(for renderID: Int) {
        guard lastSubmittedRender?.renderID == renderID else { return }
        lastSubmittedRender?.key.theme = theme
        lastSubmittedRender?.key.allowRemoteImages = allowRemoteImages
        lastSubmittedRender?.key.lineBreaks = lineBreaks
    }

    /// A failed delivery or rejected export promise cannot confirm the DOM. Release
    /// only this request, even if its dispatch watchdog has already fired.
    private func renderDeliveryFailed(_ renderID: Int) {
        if lastSubmittedRender?.renderID == renderID {
            lastSubmittedRender = nil
        }
        failPendingExportRender(reason: "render-script-failed", matchingRenderID: renderID)
        renderDidSettle(renderID)
    }

    private func startRenderWatchdog(for renderID: Int) {
        renderDispatch.watchdogTask?.cancel()
        let timeout = renderWatchdogNanoseconds
        renderDispatch.watchdogTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: timeout) } catch { return }
            self?.renderDidSettle(renderID)
        }
    }

    /// The document text goes to WebKit as a string argument: no JSON encoding, no copy into
    /// a script source, and no JavaScript parse of the whole text. The message is the one
    /// `BridgeMessage.render` encodes, so the bridge protocol is unchanged.
    private func sendRender(_ payload: RenderPayload, completion: @escaping @MainActor (Bool) -> Void) {
        if let bridgeTransportOverrideForTesting {
            bridgeTransportOverrideForTesting(.render(payload), completion)
            return
        }
        // Keep the offscreen WebKit call outstanding through asynchronous diagram layout.
        // Only the matching renderComplete can authorize export, never this callback.
        let script = payload.isExport
            ? "await window.PlainsongBridge.receive(message);"
            : "window.PlainsongBridge.receive(message);"
        webView.callAsyncJavaScript(
            script,
            arguments: ["message": Self.renderMessageBody(payload)],
            in: nil,
            in: .page
        ) { result in
            if case .failure = result {
                completion(false)
            } else {
                completion(true)
            }
        }
    }

    /// `BridgeMessage.render(payload)` as Foundation objects. A nil `baseDir` is omitted,
    /// as `JSONEncoder` omits it; Booleans stay `CFBoolean` so JavaScript sees `true`/`false`.
    nonisolated static func renderMessageBody(_ payload: RenderPayload) -> [String: Any] {
        var body: [String: Any] = [
            "renderID": payload.renderID,
            "version": payload.version,
            "fileKind": payload.fileKind.rawValue,
            "text": payload.text,
            "assetRootID": payload.assetRootID,
            "theme": payload.theme,
            "allowRemoteImages": payload.allowRemoteImages,
            "lineBreaks": payload.lineBreaks.rawValue,
            "isExport": payload.isExport,
        ]
        if let baseDir = payload.baseDir {
            body["baseDir"] = baseDir
        }
        return ["name": BridgeMessageName.render.rawValue, "payload": body]
    }
}

struct PreviewAssetContextCacheEntry {
    let fileURL: URL?
    let workspaceRootURL: URL?
    let context: PreviewAssetContext
}

extension PreviewController {
    /// `assetContext(fileURL:workspaceRootURL:)` resolves symlinks on two URLs; every
    /// keystroke's render asked the same question, so the answer is kept per pair. The
    /// asset handler still checks containment and symlinks on every request (§7.1).
    func cachedAssetContext(fileURL: URL?) -> PreviewAssetContext {
        if let assetContextCache,
           assetContextCache.fileURL == fileURL,
           assetContextCache.workspaceRootURL == workspaceAssetRootURL
        {
            return assetContextCache.context
        }
        let context = Self.assetContext(fileURL: fileURL, workspaceRootURL: workspaceAssetRootURL)
        assetContextCache = PreviewAssetContextCacheEntry(
            fileURL: fileURL,
            workspaceRootURL: workspaceAssetRootURL,
            context: context
        )
        return context
    }
}
