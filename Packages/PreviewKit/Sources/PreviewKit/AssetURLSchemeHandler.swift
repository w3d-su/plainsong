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

final class AssetURLSchemeHandler: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    private struct LockedState: @unchecked Sendable {
        var allowedRoot: URL?, token = UUID().uuidString, access: PreviewAssetAccessContext?
        var providerGrantInstalled = false, reportedMissingDirectoryGrant = false, invalidated = false
        var macGeneration: UInt64 = 0, active: Set<ObjectIdentifier> = [], stopped: Set<ObjectIdentifier> = []
        var reads: [ObjectIdentifier: Task<Void, Never>] = [:], reader: (any PreviewAssetReading)?
    }

    private struct TaskSink: @unchecked Sendable {
        let url: () -> URL?, resp: (URLResponse) -> Void, data: (Data) -> Void, done: () -> Void, fail: (Error) -> Void
    }

    private typealias Failure = PreviewAssetReadFailure
    private struct LockedJob: Sendable { let url: URL, token: String, access: PreviewAssetAccessContext, root: URL }
    private struct ReadJob: @unchecked Sendable { let sink: TaskSink, id: ObjectIdentifier, info: LockedJob, req: UUID }

    private nonisolated static let macDirectGrantIdentity = UUID(uuidString: "C0FFEE00-0000-4000-8000-000000000007")!
    private let lock = OSAllocatedUnfairLock(initialState: LockedState())
    @MainActor var onCurrentFailure: (@MainActor (PreviewAssetReadFailure) -> Void)?

    func installReader(_ reader: (any PreviewAssetReading)?) {
        lock.withLock { $0.reader = reader }
    }

    func currentReader() -> (any PreviewAssetReading)? {
        lock.withLock { $0.reader }
    }

    func currentPlainsongRootToken() -> String {
        lock.withLock { $0.token }
    }

    func isCurrent(_ context: PreviewAssetAccessContext) -> Bool {
        lock.withLock { AssetAuthority.matches($0.access, context) }
    }

    var trackedTaskCount: Int {
        lock.withLock { $0.active.count + $0.stopped.count + $0.reads.count }
    }

    @discardableResult
    func updateAllowedRoot(_ root: URL?) -> String {
        lock.withLock { st in
            let changed = !(st.allowedRoot?.absoluteString ?? "").utf8.elementsEqual((root?.absoluteString ?? "").utf8)
            if changed || st.providerGrantInstalled {
                st.token = UUID().uuidString
                st.providerGrantInstalled = false
                if let root {
                    st.macGeneration += 1
                    st.access = .init(
                        allowedRoot: root, rootToken: UUID(),
                        grantIdentity: Self.macDirectGrantIdentity, accessGeneration: st.macGeneration
                    )
                } else { st.access = nil }
            }
            st.allowedRoot = root
            return st.token
        }
    }

    func updateAuthority(_ context: PreviewAssetAccessContext?) -> (token: String, reportsMissingDirectoryGrant: Bool) {
        lock.withLock { st in
            if !AssetAuthority.matches(st.access, context) { st.token = UUID().uuidString }
            st.access = context
            st.allowedRoot = context?.allowedRoot
            st.providerGrantInstalled = context != nil
            let missing = context == nil && !st.reportedMissingDirectoryGrant
            st.reportedMissingDirectoryGrant = context == nil
            return (st.token, missing)
        }
    }

    nonisolated func invalidateReads() {
        lock.withLock { st -> [Task<Void, Never>] in
            st.invalidated = true
            st.token = UUID().uuidString
            st.access = nil
            st.allowedRoot = nil
            let tasks = Array(st.reads.values)
            st.reads.removeAll()
            return tasks
        }.forEach { $0.cancel() }
    }

    func webView(_: WKWebView, start task: any WKURLSchemeTask) {
        let sink = TaskSink(
            url: { task.request.url }, resp: task.didReceive,
            data: task.didReceive, done: task.didFinish, fail: task.didFailWithError
        )
        start(sink, taskID: ObjectIdentifier(task as AnyObject))
    }

    func webView(_: WKWebView, stop task: any WKURLSchemeTask) {
        stopTask(ObjectIdentifier(task as AnyObject))
    }

    func start(_ task: any PreviewAssetSchemeTask) {
        let sink = TaskSink(
            url: { task.requestURL }, resp: task.receive(response:),
            data: task.receive(data:), done: task.finish, fail: task.fail
        )
        start(sink, taskID: ObjectIdentifier(task))
    }

    func stop(_ task: any PreviewAssetSchemeTask) {
        stopTask(ObjectIdentifier(task))
    }

    private func stopTask(_ taskID: ObjectIdentifier) {
        lock.withLock { st -> Task<Void, Never>? in
            if st.active.contains(taskID) { st.stopped.insert(taskID) }
            return st.reads.removeValue(forKey: taskID)
        }?.cancel()
    }

    /// LANE07_COMPLETION_FENCE: delivers a read only when token, grant, and generation still match.
    private func permittedRoot(for job: ReadJob) -> URL? {
        lock.withLock { st in
            !st.stopped.contains(job.id) && !st.invalidated && job.info.token == st.token
                && AssetAuthority.matches(job.info.access, st.access) ? st.allowedRoot : nil
        }
    }

    private func beginJob(taskID: ObjectIdentifier, requestURL: URL?) -> Result<LockedJob?, Error> {
        lock.withLock { st in
            st.stopped.remove(taskID)
            if st.invalidated { return .success(nil) }
            guard let url = requestURL else { return .failure(URLError(.badURL)) }
            guard let root = st.allowedRoot, let acc = st.access else { return .failure(Failure.unavailable) }
            let token = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "plainsong-root" }?.value
            guard token == st.token else { return .failure(CocoaError(.fileReadNoPermission)) }
            st.active.insert(taskID)
            return .success(.init(url: url, token: st.token, access: acc, root: root))
        }
    }

    private func start(_ sink: TaskSink, taskID id: ObjectIdentifier) {
        switch beginJob(taskID: id, requestURL: sink.url()) {
        case .success(nil): return
        case .failure(Failure.unavailable):
            sink.fail(CocoaError(.fileReadNoPermission))
            Task { @MainActor [weak self] in
                if let self, !lock.withLock({ $0.invalidated }) { onCurrentFailure?(.unavailable) } // BUG-21
            }
        case let .failure(error): sink.fail(error)
        case let .success(info?):
            let job = ReadJob(sink: sink, id: id, info: info, req: UUID()), reader = currentReader()
            let readTask = Task.detached { [weak self] in
                defer { self?.lock.withLock {
                    $0.active.remove(id)
                    $0.stopped.remove(id)
                    $0.reads[id] = nil
                } }
                await self?.executeRead(job, reader: reader)
            }
            let superseded = lock.withLock { st -> Bool in
                if st.invalidated || st.stopped.contains(id) { return true }
                if st.active.contains(id) { st.reads[id] = readTask }
                return false
            }
            if superseded { readTask.cancel() }
        }
    }

    private nonisolated func executeRead(_ job: ReadJob, reader: (any PreviewAssetReading)?) async {
        do {
            let resolved = try AssetURLResolver(allowedRoot: job.info.root).resolve(job.info.url)
            if !AssetURLPolicy.isSVG(resolved) { _ = try AssetURLPolicy.mimeType(for: resolved) }
            let maxBytes = AssetURLPolicy.maximumPreviewByteCount(for: resolved)
            if let sz = try? resolved.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(sz) > maxBytes {
                throw AssetURLPolicyError.fileTooLarge(actualBytes: Int64(sz), maxBytes: maxBytes)
            }
            guard await MainActor.run(body: { permittedRoot(for: job) != nil }) else { return }
            try Task.checkCancellation()
            guard let reader else {
                await failCurrent(job, failure: .unavailable)
                return
            }
            let result = try await reader.read(.init(
                requestID: job.req, resolvedURL: resolved, access: job.info.access,
                maximumByteCount: Int(exactly: maxBytes) ?? .max
            ))
            try Task.checkCancellation()
            guard let root = await MainActor.run(body: { () -> URL? in
                guard let root = permittedRoot(for: job) else { return nil }
                guard result.requestID == job.req, AssetAuthority.matches(result.access, job.info.access) else {
                    failCurrent(job, failure: .accessChanged)
                    return nil
                }
                return root
            }) else { return }
            let prepared = try AssetFilesystemPreparation.containedAsset(
                result.bytes, fileURL: result.coordinatedURL, requestedURL: resolved, root: root
            )
            try Task.checkCancellation()
            await deliver(prepared, for: job)
        } catch is CancellationError { return } catch { await failCurrent(job, failure: .mapped(from: error)) }
    }

    @MainActor
    private func deliver(_ prepared: AssetFilesystemPreparation.ContainedAsset, for job: ReadJob) {
        let ok = { self.permittedRoot(for: job) != nil }
        guard ok() else { return }
        guard let response = AssetDeliveryResponse.make(url: job.sink.url() ?? prepared.fileURL, asset: prepared.asset)
        else {
            failCurrent(job, failure: .providerFailed)
            return
        }
        job.sink.resp(response)
        guard ok() else { return }
        job.sink.data(prepared.asset.data)
        guard ok() else { return }
        job.sink.done()
    }

    @MainActor
    private func failCurrent(_ job: ReadJob, failure: PreviewAssetReadFailure) {
        guard permittedRoot(for: job) != nil else { return }
        let error: Error = switch failure {
        case .unavailable, .accessChanged, .outsideRoot: CocoaError(.fileReadNoPermission)
        case .unsupportedType: CocoaError(.fileReadCorruptFile)
        case .tooLarge: CocoaError(.fileReadTooLarge)
        case .providerFailed: CocoaError(.fileReadUnknown)
        }
        job.sink.fail(error)
        onCurrentFailure?(failure)
    }
}
