import Foundation

enum AssetReadBegin: Sendable {
    case ready(AssetReadCapture)
    case missingURL
    case staleToken
    case missingAuthority
    case exportOnly
    case invalidated
}

final class AssetURLSchemeHandlerState: @unchecked Sendable {
    private let lock = NSLock()
    private var allowedRoot: URL?
    private var plainsongRootToken = UUID().uuidString
    private var access: PreviewAssetAccessContext?
    private var providerGrantInstalled = false
    private var exportOnly = false
    private var reportedMissingDirectoryGrant = false
    private var macGeneration: UInt64 = 0
    private var invalidated = false
    /// Scheme tasks whose read has begun and not yet returned. The read holds its scheme
    /// task until it returns, so an identifier here cannot be reused by a later task.
    private var activeTaskIDs: Set<ObjectIdentifier> = []
    private var stoppedTaskIDs: Set<ObjectIdentifier> = []
    private var reads: [ObjectIdentifier: Task<Void, Never>] = [:]

    func updateAllowedRoot(_ root: URL?) -> String {
        lock.lock()
        defer { lock.unlock() }
        let previousSpelling = allowedRoot?.absoluteString ?? ""
        let nextSpelling = root?.absoluteString ?? ""
        if !previousSpelling.utf8.elementsEqual(nextSpelling.utf8) || providerGrantInstalled || exportOnly {
            plainsongRootToken = UUID().uuidString
            if let root {
                macGeneration += 1
                access = PreviewAssetAccessContext(
                    allowedRoot: root,
                    rootToken: UUID(),
                    grantIdentity: Self.macDirectGrantIdentity,
                    accessGeneration: macGeneration
                )
            } else {
                access = nil
            }
            providerGrantInstalled = false
            exportOnly = false
        }
        allowedRoot = root
        return plainsongRootToken
    }

    func updateAuthority(
        _ context: PreviewAssetAccessContext?, forExport: Bool = false
    ) -> AssetAuthorityInstallation {
        lock.lock()
        defer { lock.unlock() }
        if exportOnly != forExport || !AssetAuthority.matches(access, context) {
            plainsongRootToken = UUID().uuidString
        }
        exportOnly = forExport
        access = context
        allowedRoot = context?.allowedRoot
        providerGrantInstalled = context != nil
        let reportsMissingDirectoryGrant: Bool
        if context == nil, !forExport {
            reportsMissingDirectoryGrant = !reportedMissingDirectoryGrant
            reportedMissingDirectoryGrant = true
        } else {
            reportedMissingDirectoryGrant = false
            reportsMissingDirectoryGrant = false
        }
        return AssetAuthorityInstallation(
            token: plainsongRootToken,
            reportsMissingDirectoryGrant: reportsMissingDirectoryGrant
        )
    }

    func currentToken() -> String {
        lock.lock()
        defer { lock.unlock() }
        return plainsongRootToken
    }

    func matches(_ context: PreviewAssetAccessContext) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return AssetAuthority.matches(access, context)
    }

    func begin(url: URL?, taskID: ObjectIdentifier) -> AssetReadBegin {
        lock.lock()
        defer { lock.unlock() }
        stoppedTaskIDs.remove(taskID)
        if invalidated {
            return .invalidated
        }
        guard let url else { return .missingURL }
        // The offscreen DOM is replaced with the sanitized export. Its provisional
        // image loads must never consume a second read or the parent's byte budget.
        guard !exportOnly else { return .exportOnly }
        guard let allowedRoot, let access else { return .missingAuthority }
        guard let requested = Self.plainsongToken(in: url), requested == plainsongRootToken else {
            return .staleToken
        }
        activeTaskIDs.insert(taskID)
        return .ready(AssetReadCapture(
            plainsongRootToken: plainsongRootToken,
            access: access,
            allowedRoot: allowedRoot,
            requestID: UUID()
        ))
    }

    func store(_ task: Task<Void, Never>, id: ObjectIdentifier) {
        lock.lock()
        let superseded = invalidated || stoppedTaskIDs.contains(id)
        if superseded {
            lock.unlock()
            task.cancel()
            return
        }
        // A read that already returned has nothing left to cancel.
        if activeTaskIDs.contains(id) {
            reads[id] = task
        }
        lock.unlock()
    }

    /// The read for `taskID` returned. Its bookkeeping goes with it; otherwise every
    /// asset request would leave a task handle and every stopped one an identifier.
    func finish(_ taskID: ObjectIdentifier) {
        lock.lock()
        defer { lock.unlock() }
        activeTaskIDs.remove(taskID)
        stoppedTaskIDs.remove(taskID)
        reads.removeValue(forKey: taskID)
    }

    var trackedTaskCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return activeTaskIDs.count + stoppedTaskIDs.count + reads.count
    }

    func stop(_ taskID: ObjectIdentifier) {
        lock.lock()
        // Only a read still running can deliver, so only that needs the stop recorded.
        if activeTaskIDs.contains(taskID) {
            stoppedTaskIDs.insert(taskID)
        }
        let task = reads.removeValue(forKey: taskID)
        lock.unlock()
        task?.cancel()
    }

    func invalidate() {
        lock.lock()
        invalidated = true
        plainsongRootToken = UUID().uuidString
        access = nil
        allowedRoot = nil
        let pending = reads
        reads.removeAll()
        lock.unlock()
        pending.values.forEach { $0.cancel() }
    }

    func permission(for capture: AssetReadCapture, taskID: ObjectIdentifier) -> AssetReadCompletionPermission {
        lock.lock()
        defer { lock.unlock() }
        return AssetReadCompletionFence.permission(
            stopped: stoppedTaskIDs.contains(taskID),
            invalidated: invalidated,
            captured: capture,
            currentToken: plainsongRootToken,
            currentAccess: access,
            currentRoot: allowedRoot
        )
    }

    private static let macDirectGrantIdentity = UUID(uuidString: "C0FFEE00-0000-4000-8000-000000000007")!

    private static func plainsongToken(in url: URL) -> String? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?
            .first { $0.name == "plainsong-root" }?
            .value
    }
}
