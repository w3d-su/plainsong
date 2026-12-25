import Darwin
import Foundation
import MarkdownCore
@preconcurrency import WebKit

public enum PreviewExportRenderResult: Equatable, Sendable {
    case completed(renderID: Int)
    case failed(reason: String, renderID: Int)
}

extension PreviewController {
    public static func makeHTMLExportController(
        websiteDataStore: WKWebsiteDataStore? = nil
    ) async throws -> PreviewController {
        try await makeHTMLExportController(
            previewIndexURL: defaultPreviewIndexURL(), websiteDataStore: websiteDataStore ?? .nonPersistent()
        )
    }

    static func makeHTMLExportController(
        previewIndexURL: URL?,
        websiteDataStore: WKWebsiteDataStore? = nil
    ) async throws -> PreviewController {
        guard let rule = await PreviewRemoteImageRuleStore.rules().blockAll else {
            throw URLError(.resourceUnavailable)
        }
        try Task.checkCancellation()
        return PreviewController(
            previewIndexURL: previewIndexURL, contentRuleList: rule,
            websiteDataStore: websiteDataStore, locksRemoteImagesOff: true
        )
    }

    public func renderForExport(_ change: DocumentTextChange) async -> PreviewExportRenderResult {
        if let reason = exportRenderFailureReason() { return .failed(reason: reason, renderID: -1) }
        return await awaitExportRender(submitRender(change))
    }

    public func renderForExport(
        _ change: DocumentTextChange,
        assetAccess: PreviewAssetAccessContext?
    ) async -> PreviewExportRenderResult {
        if let reason = exportRenderFailureReason() { return .failed(reason: reason, renderID: -1) }
        let install = assetSchemeHandler.updateAuthority(assetAccess)
        exportAssetAccess = assetAccess
        let rid = prepareRender(
            change, session: nil, identity: nil,
            assetContext: Self.grantedAssetContext(fileURL: change.fileURL, access: assetAccess),
            assetRootID: install.token
        )
        return await awaitExportRender(rid)
    }

    private func exportRenderFailureReason() -> String? {
        if Task.isCancelled { return "cancelled" }
        if isInvalidated { return "invalidated" }
        if webContentProcessTerminated, !recoversFromWebContentTermination {
            return "web-content-process-terminated"
        }
        return nil
    }

    private func awaitExportRender(_ renderID: Int) async -> PreviewExportRenderResult {
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                guard !Task.isCancelled else {
                    cont.resume(returning: .failed(reason: "cancelled", renderID: renderID)); return
                }
                let waiter = CancellableTimeoutWaiter<PreviewExportRenderResult>(
                    continuation: cont, timeoutNanoseconds: exportTimeoutNanoseconds
                ) { [weak self] in
                    if self?.pendingExportRender?.renderID == renderID { self?.pendingExportRender = nil }
                    return .failed(reason: "timeout", renderID: renderID)
                }
                pendingExportRender = PendingExportRender(renderID: renderID, waiter: waiter)
            }
        } onCancel: { [weak self] in
            Task { @MainActor [weak self] in
                self?.failPendingExportRender(reason: "cancelled", matchingRenderID: renderID)
            }
        }
    }

    func completePendingExportRender(_ renderID: Int) {
        guard pendingExportRender?.renderID == renderID else { return }
        finishPendingExportRender(.completed(renderID: renderID))
    }

    func failPendingExportRender(reason: String, matchingRenderID: Int? = nil) {
        guard let pending = pendingExportRender,
              matchingRenderID == nil || matchingRenderID == pending.renderID else { return }
        finishPendingExportRender(.failed(reason: reason, renderID: pending.renderID))
    }

    func failPendingExportWork(reason: String) {
        failPendingExportRender(reason: reason)
        failPendingHTMLExport(reason: reason)
    }

    private func finishPendingExportRender(_ result: PreviewExportRenderResult) {
        guard let pending = pendingExportRender else { return }
        pendingExportRender = nil
        pending.waiter.resolve(result)
    }

    public func exportHTML(matchingRenderID renderID: Int) async -> PreviewHTMLExportResult {
        let exportID = nextExportID
        nextExportID += 1
        guard !Task.isCancelled else { return .failed(reason: "cancelled", exportID: exportID, renderID: renderID) }
        guard isReady, renderID == scrollDeliveryState.completedRenderID else {
            return .failed(reason: "stale-or-missing-render", exportID: exportID, renderID: renderID)
        }
        failPendingHTMLExport(reason: "superseded")

        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                guard !Task.isCancelled else {
                    cont.resume(returning: .failed(reason: "cancelled", exportID: exportID, renderID: renderID))
                    return
                }
                let waiter = CancellableTimeoutWaiter<PreviewHTMLExportResult>(
                    continuation: cont, timeoutNanoseconds: exportTimeoutNanoseconds
                ) { [weak self] in
                    self?.clearPendingHTMLExportTasks(matchingExportID: exportID)
                    return .failed(reason: "timeout", exportID: exportID, renderID: renderID)
                }
                let source = exportSourceText
                // BUG-22 fix: unified frontmatter title extraction matching ExportFileName.
                let prep = Task.detached { [weak self] in
                    let title = ExportFileName.frontmatterTitle(in: source)
                    guard !Task.isCancelled else { return }
                    await self?.beginHTMLExport(exportID: exportID, title: title)
                }
                pendingHTMLExport = PendingHTMLExport(
                    exportID: exportID, renderID: renderID, waiter: waiter, preparationTask: prep
                )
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
            guard pending.phase == .discovery else { failPendingHTMLExport(reason: "invalid-export-phase"); return }
            guard Set(resources.map(\.resourceID)).count == resources.count else {
                failPendingHTMLExport(reason: "invalid-export-resources"); return
            }
            pendingHTMLExport?.phase = .finalization
            let exportID = pending.exportID
            let assetRoot = exportAssetRootURL
            let previewDir = previewIndexURL?.deletingLastPathComponent()
            let access = exportAssetAccess
            let reader = assetSchemeHandler.currentReader()
            pendingHTMLExport?.resolutionTask = Task.detached { [weak self] in
                let outcomes: [ExportResourceOutcome] = if let access {
                    await ExportResourceResolver.resolve(
                        resources, assetRoot: assetRoot, previewDirectory: previewDir,
                        loadAsset: Self.exportAssetLoader(reader: reader, access: access)
                    )
                } else {
                    await ExportResourceResolver.resolve(
                        resources, assetRoot: assetRoot, previewDirectory: previewDir,
                        loadAsset: { url in try AssetURLPolicy.loadAsset(at: url, inside: assetRoot) }
                    )
                }
                guard !Task.isCancelled else { return }
                await self?.completeResourceResolution(exportID: exportID, outcomes: outcomes)
            }
        case let .ready(html):
            guard pending.phase == .finalization else { failPendingHTMLExport(reason: "invalid-export-phase"); return }
            finishHTMLExport(.ready(html: html, exportID: payload.exportID, renderID: payload.renderID))
        case let .failed(reason):
            failPendingHTMLExport(reason: reason)
        }
    }

    nonisolated static func exportAssetLoader(
        reader: (any PreviewAssetReading)?,
        access: PreviewAssetAccessContext
    ) -> @Sendable (URL) async throws -> AssetURLPolicyResult {
        { fileURL in
            guard let reader else { throw PreviewAssetReadFailure.unavailable }
            _ = try AssetURLPolicy.mimeType(for: fileURL)
            let req = PreviewAssetReadRequest(
                requestID: UUID(), resolvedURL: fileURL, access: access,
                maximumByteCount: Int(exactly: AssetURLPolicy.maxAssetBytes) ?? .max
            )
            let result = try await reader.read(req)
            try Task.checkCancellation()
            guard result.requestID == req.requestID, AssetAuthority.matches(result.access, access) else {
                throw PreviewAssetReadFailure.accessChanged
            }
            let contained = try AssetContainment.fileURL(result.coordinatedURL, isContainedIn: access.allowedRoot)
            return try AssetURLPolicy.deliveredAsset(data: result.bytes, fileURL: contained)
        }
    }

    func failPendingHTMLExport(reason: String, matchingExportID: Int? = nil) {
        guard let pending = pendingHTMLExport,
              matchingExportID == nil || matchingExportID == pending.exportID else { return }
        finishHTMLExport(.failed(reason: reason, exportID: pending.exportID, renderID: pending.renderID))
    }

    private func completeResourceResolution(exportID: Int, outcomes: [ExportResourceOutcome]) {
        guard let pending = pendingHTMLExport, pending.exportID == exportID, pending.phase == .finalization else {
            return
        }
        sendExportRequest(pending, phase: .finalization, outcomes: outcomes)
    }

    private func clearPendingHTMLExportTasks(matchingExportID: Int) {
        guard let pending = pendingHTMLExport, pending.exportID == matchingExportID else { return }
        pendingHTMLExport = nil
        pending.preparationTask?.cancel()
        pending.resolutionTask?.cancel()
    }

    private func finishHTMLExport(_ result: PreviewHTMLExportResult) {
        guard let pending = pendingHTMLExport else { return }
        pendingHTMLExport = nil
        pending.preparationTask?.cancel()
        pending.resolutionTask?.cancel()
        pending.waiter.resolve(result)
    }
}

struct PendingExportRender {
    let renderID: Int
    let waiter: CancellableTimeoutWaiter<PreviewExportRenderResult>
}

struct PendingHTMLExport {
    let exportID: Int
    let renderID: Int
    let waiter: CancellableTimeoutWaiter<PreviewHTMLExportResult>
    var phase: ExportHTMLPhase = .discovery
    var documentTitle: String?
    var preparationTask: Task<Void, Never>?
    var resolutionTask: Task<Void, Never>?

    @MainActor
    init(
        exportID: Int,
        renderID: Int,
        waiter: CancellableTimeoutWaiter<PreviewHTMLExportResult>,
        phase: ExportHTMLPhase = .discovery,
        preparationTask: Task<Void, Never>? = nil
    ) {
        self.exportID = exportID; self.renderID = renderID; self.waiter = waiter
        self.phase = phase; self.preparationTask = preparationTask
    }

    @MainActor
    init(
        exportID: Int,
        renderID: Int,
        continuation: CheckedContinuation<PreviewHTMLExportResult, Never>,
        phase: ExportHTMLPhase = .discovery
    ) {
        self.init(
            exportID: exportID, renderID: renderID,
            waiter: CancellableTimeoutWaiter(continuation: continuation), phase: phase
        )
    }
}

extension PreviewHTMLExportResult {
    static let omittedImagePlaceholderTag = #"<span class="export-image-placeholder" role="img""#

    public var omittedImageCount: Int {
        guard case let .ready(html, _, _) = self else { return 0 }
        return Self.occurrences(of: Self.omittedImagePlaceholderTag, in: html)
    }

    static func occurrences(of marker: String, in text: String) -> Int {
        var copy = text
        let needle = Array(marker.utf8)
        guard !needle.isEmpty else { return 0 }
        return copy.withUTF8 { hay in
            guard let base = hay.baseAddress, hay.count >= needle.count else { return 0 }
            return needle.withUnsafeBufferPointer { pat in
                var count = 0
                var offset = 0
                while hay.count - offset >= pat.count,
                      let hit = memmem(base + offset, hay.count - offset, pat.baseAddress, pat.count)
                {
                    count += 1
                    offset = UnsafeRawPointer(hit) - UnsafeRawPointer(base) + pat.count
                }
                return count
            }
        }
    }
}
