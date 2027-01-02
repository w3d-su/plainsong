import Foundation
import MarkdownCore
@preconcurrency import WebKit

/// The outcome of one dedicated offscreen export render (`docs/export-gates.md` D1).
public enum PreviewExportRenderResult: Equatable, Sendable {
    case completed(renderID: Int), failed(reason: String, renderID: Int)
}

extension PreviewController {
    public static func makeHTMLExportController(websiteDataStore: WKWebsiteDataStore? = nil) async throws
        -> PreviewController
    {
        try await makeHTMLExportController(
            previewIndexURL: defaultPreviewIndexURL(), websiteDataStore: websiteDataStore ?? .nonPersistent()
        )
    }

    static func makeHTMLExportController(
        previewIndexURL: URL?, websiteDataStore: WKWebsiteDataStore? = nil
    ) async throws -> PreviewController {
        guard let rule = await PreviewRemoteImageRuleStore.rules().blockAll
        else { throw URLError(.resourceUnavailable) }
        try Task.checkCancellation()
        return PreviewController(
            previewIndexURL: previewIndexURL, contentRuleList: rule,
            websiteDataStore: websiteDataStore, locksRemoteImagesOff: true
        )
    }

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
        await runExportRender { submitRender(change) }
    }

    /// iOS D1: the same wait, under the scene's grant authority instead of a Mac root.
    ///
    /// `assetAccess` is the directory grant the live preview uses
    /// (`IOSWorkspaceAccessService.previewContext(for:)`), so the installed reader serves
    /// `asset://` loads and HTML export embeds through that reader. A nil context (a
    /// single-file grant) never promotes the file's parent: local images become placeholders,
    /// as in the live preview.
    public func renderForExport(
        _ change: DocumentTextChange, assetAccess: PreviewAssetAccessContext?
    ) async -> PreviewExportRenderResult {
        await runExportRender {
            let install = assetSchemeHandler.updateAuthority(assetAccess)
            exportAssetAccess = assetAccess
            let ctx = Self.grantedAssetContext(fileURL: change.fileURL, access: assetAccess)
            return prepareRender(change, session: nil, identity: nil, assetContext: ctx, assetRootID: install.token)
        }
    }

    private func runExportRender(_ start: () -> Int) async -> PreviewExportRenderResult {
        if Task.isCancelled { return .failed(reason: "cancelled", renderID: -1) }
        if isInvalidated { return .failed(reason: "invalidated", renderID: -1) }
        if webContentProcessTerminated, !recoversFromWebContentTermination {
            return .failed(reason: "web-content-process-terminated", renderID: -1)
        }
        let rid = start()
        return await CancellableTimeoutWaiter.run(timeout: exportTimeoutNanoseconds, abort: { [weak self] timedOut in
            if self?.pendingExportRender?.renderID == rid { self?.pendingExportRender = nil }
            return .failed(reason: timedOut ? "timeout" : "cancelled", renderID: rid)
        }, start: { pendingExportRender = PendingExportRender(renderID: rid, waiter: $0) })
    }

    /// One lifecycle event (a newer render, invalidation, or WebContent termination) resolves
    /// both the export-render wait and any pending HTML export.
    func failPendingExportWork(reason: String) {
        if let pending = pendingExportRender {
            pendingExportRender = nil
            pending.waiter.resolve(.failed(reason: reason, renderID: pending.renderID))
        }
        failPendingHTMLExport(reason: reason)
    }

    /// D1: call only on a dedicated offscreen controller with remote images disabled,
    /// never the visible pane's controller. Its owner must invalidate it on completion.
    public func exportHTML(matchingRenderID renderID: Int) async -> PreviewHTMLExportResult {
        let eid = nextExportID
        nextExportID += 1
        guard !Task.isCancelled else { return .failed(reason: "cancelled", exportID: eid, renderID: renderID) }
        guard isReady, renderID == scrollDeliveryState.completedRenderID else {
            return .failed(reason: "stale-or-missing-render", exportID: eid, renderID: renderID)
        }
        failPendingHTMLExport(reason: "superseded")
        return await CancellableTimeoutWaiter.run(timeout: exportTimeoutNanoseconds, abort: { [weak self] timedOut in
            _ = self?.takePendingHTMLExport(matchingExportID: eid)
            return .failed(reason: timedOut ? "timeout" : "cancelled", exportID: eid, renderID: renderID)
        }, start: { waiter in
            // Reuse MarkdownCore's YAML parser only on export, off the typing path.
            let source = exportSourceText
            let prep = Task.detached { [weak self] in
                let parsed = Frontmatter.parse(source)
                // Unlike the file name, the document title keeps a value YAML reads as a date or a number.
                let title = parsed.isMalformed ? nil : parsed.block?.fieldValues["title"]?.stringValue
                guard !Task.isCancelled else { return }
                await self?.beginHTMLExport(exportID: eid, title: title)
            }
            pendingHTMLExport = .init(exportID: eid, renderID: renderID, waiter: waiter, preparationTask: prep)
        })
    }

    private func beginHTMLExport(exportID: Int, title: String?) {
        guard pendingHTMLExport?.exportID == exportID else { return }
        pendingHTMLExport?.documentTitle = title
        if let pending = pendingHTMLExport { sendExportRequest(pending, phase: .discovery) }
    }

    private func finishResourceResolution(exportID: Int, outcomes: [ExportResourceOutcome]) {
        guard let pending = pendingHTMLExport,
              pending.exportID == exportID, pending.phase == .finalization else { return }
        sendExportRequest(pending, phase: .finalization, outcomes: outcomes)
    }

    private func sendExportRequest(
        _ pending: PendingHTMLExport, phase: ExportHTMLPhase, outcomes: [ExportResourceOutcome] = []
    ) {
        let payload = ExportHTMLPayload(
            exportID: pending.exportID, renderID: pending.renderID, phase: phase,
            documentTitle: pending.documentTitle, resourceOutcomes: outcomes
        )
        send(.exportHTML(payload)) { [weak self] ok in
            if !ok { self?.failPendingHTMLExport(reason: "bridge-send-failed", matchingExportID: pending.exportID) }
        }
    }

    func handleExportHTMLResult(_ payload: ExportHTMLResultPayload) {
        guard let pending = pendingHTMLExport,
              pending.exportID == payload.exportID, pending.renderID == payload.renderID else { return }
        switch payload.state {
        case let .resourcesNeeded(resources):
            guard pending.phase == .discovery else {
                failPendingHTMLExport(reason: "invalid-export-phase")
                return
            }
            // Outcomes and v8 `dataURIFrom` references pair by ID, so IDs must be unique.
            guard Set(resources.map(\.resourceID)).count == resources.count else {
                failPendingHTMLExport(reason: "invalid-export-resources")
                return
            }
            pendingHTMLExport?.phase = .finalization
            let eid = pending.exportID, root = exportAssetRootURL, dir = previewIndexURL?.deletingLastPathComponent()
            let access = exportAssetAccess, reader = assetSchemeHandler.currentReader()
            let loader: @Sendable (URL) async throws -> AssetURLPolicyResult = if let access {
                Self.exportAssetLoader(reader: reader, access: access)
            } else { { try AssetURLPolicy.loadAsset(at: $0, inside: root) } }
            pendingHTMLExport?.resolutionTask = Task.detached { [weak self] in
                let outs = await ExportResourceResolver.resolve(
                    resources, assetRoot: root, previewDirectory: dir, loadAsset: loader
                )
                guard !Task.isCancelled else { return }
                await self?.finishResourceResolution(exportID: eid, outcomes: outs)
            }
        case let .ready(html):
            guard pending.phase == .finalization else {
                failPendingHTMLExport(reason: "invalid-export-phase")
                return
            }
            let out = PreviewHTMLExportResult.ready(html: html, exportID: payload.exportID, renderID: payload.renderID)
            takePendingHTMLExport()?.waiter.resolve(out)
        case let .failed(reason): failPendingHTMLExport(reason: reason)
        }
    }

    /// Reads one export image through the provider reader and applies the same checks as
    /// `asset://` delivery: the result must answer this request under the same authority,
    /// stay inside the root after symlinks, and pass the type allowlist and size cap.
    nonisolated static func exportAssetLoader(
        reader: (any PreviewAssetReading)?, access: PreviewAssetAccessContext
    ) -> @Sendable (URL) async throws -> AssetURLPolicyResult {
        { fileURL in
            guard let reader else { throw PreviewAssetReadFailure.unavailable }
            _ = try AssetURLPolicy.mimeType(for: fileURL)
            let req = PreviewAssetReadRequest(
                requestID: UUID(), resolvedURL: fileURL, access: access,
                maximumByteCount: Int(exactly: AssetURLPolicy.maxAssetBytes) ?? .max
            )
            let res = try await reader.read(req)
            try Task.checkCancellation()
            guard res.requestID == req.requestID, AssetAuthority.matches(res.access, access) else {
                throw PreviewAssetReadFailure.accessChanged
            }
            let contained = try AssetContainment.fileURL(res.coordinatedURL, isContainedIn: access.allowedRoot)
            return try AssetURLPolicy.deliveredAsset(data: res.bytes, fileURL: contained)
        }
    }

    func failPendingHTMLExport(reason: String, matchingExportID: Int? = nil) {
        guard let pending = takePendingHTMLExport(matchingExportID: matchingExportID) else { return }
        pending.waiter.resolve(.failed(reason: reason, exportID: pending.exportID, renderID: pending.renderID))
    }

    private func takePendingHTMLExport(matchingExportID: Int? = nil) -> PendingHTMLExport? {
        guard let pending = pendingHTMLExport,
              matchingExportID == nil || matchingExportID == pending.exportID else { return nil }
        pendingHTMLExport = nil
        pending.preparationTask?.cancel()
        pending.resolutionTask?.cancel()
        return pending
    }
}

struct PendingExportRender { let renderID: Int, waiter: CancellableTimeoutWaiter<PreviewExportRenderResult> }

@MainActor
struct PendingHTMLExport {
    let exportID: Int, renderID: Int, waiter: CancellableTimeoutWaiter<PreviewHTMLExportResult>
    var phase: ExportHTMLPhase = .discovery, documentTitle: String?
    var preparationTask: Task<Void, Never>?, resolutionTask: Task<Void, Never>?
}

extension PendingHTMLExport {
    @MainActor init(
        exportID: Int, renderID: Int, continuation: CheckedContinuation<PreviewHTMLExportResult, Never>,
        phase: ExportHTMLPhase = .discovery
    ) {
        self.init(exportID: exportID, renderID: renderID, waiter: .init(continuation: continuation), phase: phase)
    }
}

public extension PreviewHTMLExportResult {
    /// How many images the D3 asset policy replaced by inert placeholders in a ready export.
    ///
    /// This counts both kinds of omission:
    /// - outcomes PreviewKit decided (containment, type, size, missing or unreadable, remote);
    /// - outcomes the serializer decided (aggregate limits, or an image WebKit could not decode).
    ///
    /// It is derived from the returned HTML alone and needs no bridge change. A failed export
    /// has no document, so it reports `0`.
    var omittedImageCount: Int {
        guard case let .ready(html, _, _) = self else { return 0 }
        let marker = #"<span class="export-image-placeholder" role="img""#
        // WebKit delivers an `NSString`. Searching it in place avoids a slow walk or a UTF-8 copy.
        let text = html as NSString
        var count = 0
        var start = 0
        while true {
            let rest = NSRange(location: start, length: text.length - start)
            let hit = text.range(of: marker, options: .literal, range: rest)
            guard hit.location != NSNotFound else { return count }
            count += 1
            start = NSMaxRange(hit)
        }
    }
}
