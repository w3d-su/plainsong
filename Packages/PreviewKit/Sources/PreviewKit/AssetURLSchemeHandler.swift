import Foundation
import os
@preconcurrency import WebKit

protocol PreviewAssetSchemeTask: AnyObject {
    var requestURL: URL? { get }
    func receive(response: URLResponse)
    func receive(data: Data)
    func finish()
    func fail(_ error: Error)
}

struct AssetAuthorityInstallation: Equatable {
    let token: String
    let reportsMissingDirectoryGrant: Bool
}

enum AssetReadBegin: Sendable {
    case ready(AssetReadCapture)
    case missingURL
    case staleToken
    case missingAuthority
    case invalidated
}

final class AssetURLSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    private struct LockedState: @unchecked Sendable {
        var allowedRoot: URL?
        var plainsongRootToken = UUID().uuidString
        var access: PreviewAssetAccessContext?
        var providerGrantInstalled = false
        var reportedMissingDirectoryGrant = false
        var macGeneration: UInt64 = 0
        var invalidated = false
        var activeTaskIDs: Set<ObjectIdentifier> = []
        var stoppedTaskIDs: Set<ObjectIdentifier> = []
        var reads: [ObjectIdentifier: Task<Void, Never>] = [:]
        var reader: (any PreviewAssetReading)?
    }

    private nonisolated static let macDirectGrantIdentity = UUID(uuidString: "C0FFEE00-0000-4000-8000-000000000007")!
    private let lock = OSAllocatedUnfairLock(initialState: LockedState())
    @MainActor var onCurrentFailure: (@MainActor (PreviewAssetReadFailure) -> Void)?

    func installReader(_ reader: (any PreviewAssetReading)?) {
        lock.withLock { $0.reader = reader }
    }

    func currentReader() -> (any PreviewAssetReading)? {
        lock.withLock { $0.reader }
    }

    @discardableResult
    func updateAllowedRoot(_ root: URL?) -> String {
        lock.withLock { state in
            let prev = state.allowedRoot?.absoluteString ?? ""
            let next = root?.absoluteString ?? ""
            if !prev.utf8.elementsEqual(next.utf8) || state.providerGrantInstalled {
                state.plainsongRootToken = UUID().uuidString
                if let root {
                    state.macGeneration += 1
                    state.access = PreviewAssetAccessContext(
                        allowedRoot: root, rootToken: UUID(),
                        grantIdentity: Self.macDirectGrantIdentity, accessGeneration: state.macGeneration
                    )
                } else {
                    state.access = nil
                }
                state.providerGrantInstalled = false
            }
            state.allowedRoot = root
            return state.plainsongRootToken
        }
    }

    func updateAuthority(_ context: PreviewAssetAccessContext?) -> AssetAuthorityInstallation {
        lock.withLock { state in
            if !AssetAuthority.matches(state.access, context) { state.plainsongRootToken = UUID().uuidString }
            state.access = context
            state.allowedRoot = context?.allowedRoot
            state.providerGrantInstalled = context != nil
            let reportsMissing = context == nil && !state.reportedMissingDirectoryGrant
            state.reportedMissingDirectoryGrant = context == nil
            return AssetAuthorityInstallation(
                token: state.plainsongRootToken,
                reportsMissingDirectoryGrant: reportsMissing
            )
        }
    }

    func currentPlainsongRootToken() -> String {
        lock.withLock { $0.plainsongRootToken }
    }

    func isCurrent(_ context: PreviewAssetAccessContext) -> Bool {
        lock.withLock { AssetAuthority.matches($0.access, context) }
    }

    var trackedTaskCount: Int {
        lock.withLock { $0.activeTaskIDs.count + $0.stoppedTaskIDs.count + $0.reads.count }
    }

    nonisolated func invalidateReads() {
        let pending = lock.withLock { state -> [Task<Void, Never>] in
            state.invalidated = true
            state.plainsongRootToken = UUID().uuidString
            state.access = nil
            state.allowedRoot = nil
            let tasks = Array(state.reads.values)
            state.reads.removeAll()
            return tasks
        }
        pending.forEach { $0.cancel() }
    }

    func webView(_: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        start(WKAssetSchemeTask(urlSchemeTask), taskID: ObjectIdentifier(urlSchemeTask as AnyObject))
    }

    func webView(_: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        stopTask(ObjectIdentifier(urlSchemeTask as AnyObject))
    }

    func start(_ task: any PreviewAssetSchemeTask) {
        start(task, taskID: ObjectIdentifier(task))
    }

    func stop(_ task: any PreviewAssetSchemeTask) {
        stopTask(ObjectIdentifier(task))
    }

    private func stopTask(_ taskID: ObjectIdentifier) {
        let task = lock.withLock { state -> Task<Void, Never>? in
            if state.activeTaskIDs.contains(taskID) { state.stoppedTaskIDs.insert(taskID) }
            return state.reads.removeValue(forKey: taskID)
        }
        task?.cancel()
    }

    private func begin(url: URL?, taskID: ObjectIdentifier) -> AssetReadBegin {
        lock.withLock { state in
            state.stoppedTaskIDs.remove(taskID)
            if state.invalidated { return .invalidated }
            guard let url else { return .missingURL }
            guard let root = state.allowedRoot, let access = state.access else { return .missingAuthority }
            let token = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "plainsong-root" }?.value
            guard token == state.plainsongRootToken else { return .staleToken }
            state.activeTaskIDs.insert(taskID)
            return .ready(AssetReadCapture(
                plainsongRootToken: state.plainsongRootToken, access: access, allowedRoot: root, requestID: UUID()
            ))
        }
    }

    private func permission(for capture: AssetReadCapture, taskID: ObjectIdentifier) -> AssetReadCompletionPermission {
        lock.withLock { state in
            let current = AssetFenceState(
                stopped: state.stoppedTaskIDs.contains(taskID), invalidated: state.invalidated,
                token: state.plainsongRootToken, access: state.access, root: state.allowedRoot
            )
            return AssetReadCompletionFence.permission(captured: capture, current: current)
        }
    }

    private func start(_ task: any PreviewAssetSchemeTask, taskID: ObjectIdentifier) {
        switch begin(url: task.requestURL, taskID: taskID) {
        case .invalidated: return
        case .missingURL: task.fail(URLError(.badURL))
        case .staleToken: task.fail(CocoaError(.fileReadNoPermission))
        case .missingAuthority:
            task.fail(CocoaError(.fileReadNoPermission))
            report(.unavailable, capture: nil, taskID: taskID)
        case let .ready(capture):
            beginRead(task, capture: capture, taskID: taskID)
        }
    }

    private func beginRead(_ task: any PreviewAssetSchemeTask, capture: AssetReadCapture, taskID: ObjectIdentifier) {
        guard let requestURL = task.requestURL else { return }
        let reader = currentReader()
        let box = SchemeTaskBox(task)
        let readTask = Task.detached { [weak self] in
            defer { self?.finishTrackedTask(taskID) }
            await self?.executeRead(requestURL: requestURL, capture: capture, taskID: taskID, reader: reader, box: box)
        }
        let superseded = lock.withLock { state -> Bool in
            if state.invalidated || state.stoppedTaskIDs.contains(taskID) { return true }
            if state.activeTaskIDs.contains(taskID) { state.reads[taskID] = readTask }
            return false
        }
        if superseded { readTask.cancel() }
    }

    private nonisolated func finishTrackedTask(_ taskID: ObjectIdentifier) {
        lock.withLock { state in
            state.activeTaskIDs.remove(taskID)
            state.stoppedTaskIDs.remove(taskID)
            state.reads.removeValue(forKey: taskID)
        }
    }

    private nonisolated func executeRead(
        requestURL: URL, capture: AssetReadCapture, taskID: ObjectIdentifier,
        reader: (any PreviewAssetReading)?, box: SchemeTaskBox
    ) async {
        let resolved: URL
        do {
            resolved = try AssetFilesystemPreparation.resolvedAssetURL(requestURL, allowedRoot: capture.allowedRoot)
        } catch {
            await failCurrent(box.task, failure: .mapped(from: error), capture: capture, taskID: taskID)
            return
        }
        guard await acceptsDelivery(capture, taskID: taskID) else { return }
        let request = PreviewAssetReadRequest(
            requestID: capture.requestID, resolvedURL: resolved, access: capture.access,
            maximumByteCount: Int(exactly: AssetURLPolicy.maximumPreviewByteCount(for: resolved)) ?? .max
        )
        do {
            try Task.checkCancellation()
            guard let reader else {
                await failCurrent(box.task, failure: .unavailable, capture: capture, taskID: taskID)
                return
            }
            let result = try await reader.read(request)
            try Task.checkCancellation()
            guard let root = await deliveryRoot(box.task, result: result, capture: capture, taskID: taskID) else {
                return
            }
            let prepared = try AssetFilesystemPreparation.containedAsset(
                result.bytes, fileURL: result.coordinatedURL, requestedURL: resolved, root: root
            )
            try Task.checkCancellation()
            await deliverPrepared(
                box.task, asset: prepared.asset, displayURL: prepared.fileURL, capture: capture, taskID: taskID
            )
        } catch is CancellationError {
            return
        } catch {
            await failCurrent(box.task, failure: .mapped(from: error), capture: capture, taskID: taskID)
        }
    }

    @MainActor
    private func acceptsDelivery(_ capture: AssetReadCapture, taskID: ObjectIdentifier) -> Bool {
        permission(for: capture, taskID: taskID).acceptsDelivery
    }

    @MainActor
    private func deliveryRoot(
        _ task: any PreviewAssetSchemeTask, result: PreviewAssetReadResult,
        capture: AssetReadCapture, taskID: ObjectIdentifier
    ) -> URL? {
        let perm = permission(for: capture, taskID: taskID)
        guard perm.acceptsDelivery, let root = perm.allowedRoot else { return nil }
        guard result.requestID == capture.requestID, AssetAuthority.matches(result.access, capture.access) else {
            failCurrent(task, failure: .accessChanged, capture: capture, taskID: taskID)
            return nil
        }
        return root
    }

    @MainActor
    private func deliverPrepared(
        _ task: any PreviewAssetSchemeTask, asset: AssetURLPolicyResult,
        displayURL: URL, capture: AssetReadCapture, taskID: ObjectIdentifier
    ) {
        guard permission(for: capture, taskID: taskID).acceptsDelivery else { return }
        guard let response = AssetDeliveryResponse.make(url: task.requestURL ?? displayURL, asset: asset) else {
            failCurrent(task, failure: .providerFailed, capture: capture, taskID: taskID)
            return
        }
        task.receive(response: response)
        guard permission(for: capture, taskID: taskID).acceptsDelivery else { return }
        task.receive(data: asset.data)
        guard permission(for: capture, taskID: taskID).acceptsDelivery else { return }
        task.finish()
    }

    @MainActor
    private func failCurrent(
        _ task: any PreviewAssetSchemeTask, failure: PreviewAssetReadFailure,
        capture: AssetReadCapture, taskID: ObjectIdentifier
    ) {
        guard permission(for: capture, taskID: taskID).acceptsDelivery else { return }
        task.fail(failure.schemeError)
        onCurrentFailure?(failure)
    }

    private func report(_ failure: PreviewAssetReadFailure, capture: AssetReadCapture?, taskID: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            // BUG-21 fix: never deliver failure events after invalidation, even when capture == nil.
            guard !lock.withLock({ $0.invalidated }) else { return }
            if let capture { guard permission(for: capture, taskID: taskID).acceptsDelivery else { return } }
            onCurrentFailure?(failure)
        }
    }
}

private extension PreviewAssetReadFailure {
    var schemeError: Error {
        switch self {
        case .unavailable, .accessChanged, .outsideRoot: CocoaError(.fileReadNoPermission)
        case .unsupportedType: CocoaError(.fileReadCorruptFile)
        case .tooLarge: CocoaError(.fileReadTooLarge)
        case .providerFailed: CocoaError(.fileReadUnknown)
        }
    }

    static func mapped(from error: Error) -> PreviewAssetReadFailure {
        switch error {
        case let failure as PreviewAssetReadFailure: return failure
        case let policy as AssetURLPolicyError:
            switch policy {
            case .unsupportedType, .kindChangedDuringRead: return .unsupportedType
            case let .rejectedSVG(reason): SVGAssetDiagnostics.logRejection(reason); return .unsupportedType
            case .fileTooLarge: return .tooLarge
            case .missingFileSize: return .providerFailed
            }
        case is AssetURLResolverError: return .outsideRoot
        default: return .providerFailed
        }
    }
}

private final class SchemeTaskBox: @unchecked Sendable {
    let task: any PreviewAssetSchemeTask
    init(_ task: any PreviewAssetSchemeTask) {
        self.task = task
    }
}

private final class WKAssetSchemeTask: PreviewAssetSchemeTask {
    private let task: any WKURLSchemeTask
    var requestURL: URL? {
        task.request.url
    }

    init(_ task: any WKURLSchemeTask) {
        self.task = task
    }

    func receive(response: URLResponse) {
        task.didReceive(response)
    }

    func receive(data: Data) {
        task.didReceive(data)
    }

    func finish() {
        task.didFinish()
    }

    func fail(_ error: Error) {
        task.didFailWithError(error)
    }
}
