import Foundation
import MarkdownCore

/// The outcome of one dedicated offscreen export render (`docs/export-gates.md` D1).
public enum PreviewExportRenderResult: Equatable, Sendable {
    /// The exact submitted render posted `renderComplete`. This is necessary but not
    /// sufficient: an MDX error also posts it while keeping stale DOM, so the caller must
    /// still pass `renderID` to `exportHTML(matchingRenderID:)`, which applies the D2 barrier.
    /// Both identifiers come from the bridge, even if the live preview watchdog
    /// already released the dispatch slot and its optional timing sample.
    case completed(renderID: Int, version: Int)
    /// The wait ended without that exact `renderComplete`. `renderID` is `-1` when nothing
    /// was submitted.
    case failed(reason: String, renderID: Int)
}

extension PreviewController {
    /// D1: submits one operation-snapshot render on a dedicated offscreen export controller
    /// and waits for that exact render's `renderComplete`.
    ///
    /// Call only on a controller the export operation owns, after `setAllowsRemoteImages(false)`
    /// and `setTheme(_:)`; never on the visible pane's controller. A render queued before the
    /// bridge is ready is sent when it becomes ready. Cancellation, the export timeout,
    /// `invalidate()`, WebContent termination, and a newer render each resolve the wait
    /// exactly once as `.failed`. The owner still invalidates the controller when the
    /// operation ends.
    public func renderForExport(_ change: DocumentTextChange) async -> PreviewExportRenderResult {
        await renderForExport(change, assetAccess: nil, assetContext: nil)
    }

    /// iOS D1: the same wait, under the scene's grant authority instead of a Mac root.
    ///
    /// `assetAccess` is the directory grant the live preview uses
    /// (`IOSWorkspaceAccessService.previewContext(for:)`). Export discovery reads each
    /// local image through that grant before installing the finalized DOM. A nil grant (a
    /// single-file grant) never promotes the file's parent: local images become placeholders,
    /// as in the live preview.
    public func renderForExport(
        _ change: DocumentTextChange,
        assetAccess: PreviewAssetAccessContext?
    ) async -> PreviewExportRenderResult {
        await renderForExport(
            change, assetAccess: assetAccess,
            assetContext: Self.grantedAssetContext(fileURL: change.fileURL, access: assetAccess)
        )
    }

    public func renderForExport(
        _ change: DocumentTextChange,
        assetContext: PreviewAssetContext
    ) async -> PreviewExportRenderResult {
        await renderForExport(change, assetAccess: assetContext.makeExportAccess(), assetContext: assetContext)
    }

    private func renderForExport(
        _ change: DocumentTextChange,
        assetAccess: PreviewAssetAccessContext?,
        assetContext: PreviewAssetContext?
    ) async -> PreviewExportRenderResult {
        guard !Task.isCancelled else {
            return .failed(reason: "cancelled", renderID: -1)
        }
        guard !isInvalidated else {
            return .failed(reason: "invalidated", renderID: -1)
        }
        // A dead renderer that is not coming back cannot post `renderComplete`.
        guard !webContentProcessTerminated || recoversFromWebContentTermination else {
            return .failed(reason: "web-content-process-terminated", renderID: -1)
        }
        let installation = assetSchemeHandler.updateAuthority(assetAccess, forExport: true)
        exportAssetAccess = assetAccess
        guard let request = prepareRender(
            change,
            session: nil,
            identity: nil,
            assetContext: assetContext ?? cachedAssetContext(fileURL: change.fileURL),
            assetRootID: installation.token,
            isExport: true
        ) else { return .failed(reason: "invalidated", renderID: -1) }
        return await awaitExportRender(request)
    }

    private func awaitExportRender(_ request: PreviewRenderRequest) async -> PreviewExportRenderResult {
        let renderID = request.renderID
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .failed(reason: "cancelled", renderID: renderID))
                    return
                }
                let deadline = ContinuousClock.now + .nanoseconds(Int64(clamping: exportTimeoutNanoseconds))
                pendingExportRender = PendingExportRender(
                    renderID: renderID, version: request.change.version, deadline: deadline, continuation: continuation
                )
                pendingExportRender?.timeoutTask = Task { [weak self] in
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                    self?.failPendingExportRender(reason: "timeout", matchingRenderID: renderID)
                }
                // Install the waiter and its deadline before even a synchronous delivery failure.
                enqueueRender(request)
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.failPendingExportRender(reason: "cancelled", matchingRenderID: renderID)
            }
        }
    }

    /// A stale render ID cannot settle the current wait. A matching ID with the wrong
    /// revision cannot authorize exporting the DOM, even when the timing sample is absent.
    func completePendingExportRender(_ payload: RenderCompletePayload) {
        guard let pending = pendingExportRender, pending.renderID == payload.renderID else { return }
        // Both callbacks run on the main actor. The timer can be queued behind
        // a late renderComplete, so enforce the same deadline in both places.
        guard ContinuousClock.now < pending.deadline else {
            failPendingExportRender(reason: "timeout")
            return
        }
        guard pending.version == payload.version else {
            failPendingExportRender(reason: "stale-or-missing-render")
            return
        }
        finishPendingExportRender(.completed(renderID: payload.renderID, version: payload.version))
    }

    func failPendingExportRender(reason: String, matchingRenderID: Int? = nil) {
        guard let pending = pendingExportRender,
              matchingRenderID == nil || matchingRenderID == pending.renderID
        else { return }
        finishPendingExportRender(.failed(reason: reason, renderID: pending.renderID))
    }

    /// One lifecycle event (a newer render, invalidation, or WebContent termination) resolves
    /// both the export-render wait and any pending HTML export.
    func failPendingExportWork(reason: String) {
        failPendingExportRender(reason: reason)
        failPendingHTMLExport(reason: reason)
    }

    private func finishPendingExportRender(_ result: PreviewExportRenderResult) {
        guard let pending = pendingExportRender else { return }
        pendingExportRender = nil
        pending.timeoutTask?.cancel()
        pending.continuation.resume(returning: result)
    }
}

struct PendingExportRender {
    let renderID: Int
    let version: Int
    let deadline: ContinuousClock.Instant
    let continuation: CheckedContinuation<PreviewExportRenderResult, Never>
    var timeoutTask: Task<Void, Never>?
}
