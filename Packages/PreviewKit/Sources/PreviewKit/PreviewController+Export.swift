import Foundation
import MarkdownCore

extension PreviewController {
    /// D1: call only on a dedicated offscreen controller with remote images disabled,
    /// never the visible pane's controller. Its owner must invalidate it on completion.
    public func exportHTML(matchingRenderID renderID: Int) async -> PreviewHTMLExportResult {
        let exportID = nextExportID
        nextExportID += 1
        let documentAppearance = exportAppearance
        guard !Task.isCancelled else {
            return .failed(reason: "cancelled", exportID: exportID, renderID: renderID)
        }
        guard isReady, renderID == scrollDeliveryState.completedRenderID else {
            return .failed(reason: "stale-or-missing-render", exportID: exportID, renderID: renderID)
        }
        failPendingHTMLExport(reason: "superseded")

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .failed(reason: "cancelled", exportID: exportID, renderID: renderID))
                    return
                }
                pendingHTMLExport = PendingHTMLExport(
                    exportID: exportID,
                    renderID: renderID,
                    documentAppearance: documentAppearance,
                    continuation: continuation
                )
                let timeout = exportTimeoutNanoseconds
                pendingHTMLExport?.timeoutTask = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: timeout) } catch { return }
                    self?.failPendingHTMLExport(reason: "timeout", matchingExportID: exportID)
                }
                // Reuse MarkdownCore's YAML parser only on export, off the typing path.
                let source = exportSourceText
                pendingHTMLExport?.preparationTask = Task.detached { [weak self] in
                    let parsed = Frontmatter.parse(source)
                    let title = parsed.error == nil ? parsed.block?.fieldValues["title"]?.stringValue : nil
                    guard !Task.isCancelled else { return }
                    await self?.beginHTMLExport(exportID: exportID, title: title)
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.failPendingHTMLExport(reason: "cancelled", matchingExportID: exportID)
            }
        }
    }

    private func beginHTMLExport(exportID: Int, title: String?) {
        guard pendingHTMLExport?.exportID == exportID else { return }
        pendingHTMLExport?.documentTitle = title
        guard let pending = pendingHTMLExport else { return }
        sendExportRequest(pending, phase: .discovery)
    }

    private func sendExportRequest(
        _ pending: PendingHTMLExport,
        phase: ExportHTMLPhase,
        outcomes: [ExportResourceOutcome] = []
    ) {
        sendExportHTML(ExportHTMLPayload(
            exportID: pending.exportID, renderID: pending.renderID, phase: phase,
            documentTitle: pending.documentTitle,
            documentAppearance: pending.documentAppearance,
            resourceOutcomes: outcomes
        )) { [weak self] succeeded in
            if !succeeded {
                self?.failPendingHTMLExport(reason: "bridge-send-failed", matchingExportID: pending.exportID)
            }
        }
    }

    func handleExportHTMLResult(_ payload: ExportHTMLResultPayload) {
        guard let pending = pendingHTMLExport,
              pending.exportID == payload.exportID,
              pending.renderID == payload.renderID
        else { return }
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
            let exportID = pending.exportID
            let assetRoot = exportAssetRootURL
            let previewDirectory = previewIndexURL?.deletingLastPathComponent()
            if let access = exportAssetAccess {
                // iOS: the grant's reader holds the lease; a direct read outside it fails.
                let load = Self.exportAssetLoader(
                    reader: assetSchemeHandler.currentReader(),
                    access: access
                )
                pendingHTMLExport?.resolutionTask = Task.detached { [weak self] in
                    let outcomes = await ExportResourceResolver.resolve(
                        resources,
                        assetRoot: assetRoot,
                        previewDirectory: previewDirectory,
                        loadAsset: load
                    )
                    guard !Task.isCancelled else { return }
                    await self?.completeResourceResolution(exportID: exportID, outcomes: outcomes)
                }
                return
            }
            pendingHTMLExport?.resolutionTask = Task.detached { [weak self] in
                let outcomes = ExportResourceResolver.resolve(
                    resources,
                    assetRoot: assetRoot,
                    previewDirectory: previewDirectory
                )
                guard !Task.isCancelled else { return }
                await self?.completeResourceResolution(exportID: exportID, outcomes: outcomes)
            }
        case let .ready(html):
            guard pending.phase == .finalization else {
                failPendingHTMLExport(reason: "invalid-export-phase")
                return
            }
            finishHTMLExport(.ready(html: html, exportID: payload.exportID, renderID: payload.renderID))
        case let .failed(reason):
            failPendingHTMLExport(reason: reason)
        }
    }

    /// Reads one export image through the provider reader and applies the same checks as
    /// `asset://` delivery: the result must answer this request under the same authority,
    /// stay inside the root after symlinks, and pass the type allowlist and size cap.
    nonisolated static func exportAssetLoader(
        reader: (any PreviewAssetReading)?,
        access: PreviewAssetAccessContext
    ) -> @Sendable (URL) async throws -> AssetURLPolicyResult {
        { fileURL in
            guard let reader else { throw PreviewAssetReadFailure.unavailable }
            _ = try AssetURLPolicy.mimeType(for: fileURL)
            let request = PreviewAssetReadRequest(
                requestID: UUID(),
                resolvedURL: fileURL,
                access: access,
                maximumByteCount: Int(exactly: AssetURLPolicy.maxAssetBytes) ?? .max
            )
            let result = try await reader.read(request)
            try Task.checkCancellation()
            guard result.requestID == request.requestID, AssetAuthority.matches(result.access, access) else {
                throw PreviewAssetReadFailure.accessChanged
            }
            let contained = try AssetContainment.fileURL(result.coordinatedURL, isContainedIn: access.allowedRoot)
            return try AssetURLPolicy.deliveredAsset(data: result.bytes, fileURL: contained)
        }
    }

    func failPendingHTMLExport(reason: String, matchingExportID: Int? = nil) {
        guard let pending = pendingHTMLExport,
              matchingExportID == nil || matchingExportID == pending.exportID
        else { return }
        finishHTMLExport(.failed(reason: reason, exportID: pending.exportID, renderID: pending.renderID))
    }

    private func completeResourceResolution(exportID: Int, outcomes: [ExportResourceOutcome]) {
        guard let pending = pendingHTMLExport,
              pending.exportID == exportID,
              pending.phase == .finalization
        else { return }
        sendExportRequest(pending, phase: .finalization, outcomes: outcomes)
    }

    private func finishHTMLExport(_ result: PreviewHTMLExportResult) {
        guard let pending = pendingHTMLExport else { return }
        pendingHTMLExport = nil
        pending.timeoutTask?.cancel()
        pending.preparationTask?.cancel()
        pending.resolutionTask?.cancel()
        pending.continuation.resume(returning: result)
    }
}

struct PendingHTMLExport {
    let exportID: Int
    let renderID: Int
    let documentAppearance: ExportHTMLAppearance?
    let continuation: CheckedContinuation<PreviewHTMLExportResult, Never>
    var phase: ExportHTMLPhase = .discovery
    var documentTitle: String?
    var timeoutTask: Task<Void, Never>?
    var preparationTask: Task<Void, Never>?
    var resolutionTask: Task<Void, Never>?
}
