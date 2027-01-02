import CryptoKit
import Foundation
import MarkdownCore
@preconcurrency import WebKit

/// PreviewKit owns the WKWebView preview, the Swift↔JS bridge (`BridgeMessage.swift`,
/// from M2), and the `asset://` URL scheme handler (project-reference.md §7).
/// Keep the bridge in sync with `preview-src/src/bridge.ts` — bump `PROTOCOL_VERSION`
/// in Swift and TypeScript in the same commit (project-reference.md §17 rule 5).
public enum PreviewKitInfo { public static let version = "0.1.0" }
enum PreviewPlatform { static let transparentPageThemes: Set = ["glacier-glass", "dusk-glass", "frosted-glass"] }

/// One render's time between being handed to JavaScript and its `renderComplete`, on the
/// `ProcessInfo.systemUptime` clock. It covers the bridge transfer, the unified pipeline,
/// highlighting and the DOM patch; Mermaid diagrams that settle later are outside it.
public struct PreviewRenderTiming: Sendable, Equatable {
    public let renderID: Int, version: Int, sentUptime: TimeInterval, completedUptime: TimeInterval
    public var duration: TimeInterval {
        completedUptime - sentUptime
    }

    public init(renderID: Int, version: Int, sentUptime: TimeInterval, completedUptime: TimeInterval) {
        self.renderID = renderID
        self.version = version
        self.sentUptime = sentUptime
        self.completedUptime = completedUptime
    }
}

/// Shared timeout + task-cancellation continuation state machine for export render, HTML export, and PDF capture.
@MainActor
final class CancellableTimeoutWaiter<Value: Sendable> {
    @MainActor private final class Box { var waiter: CancellableTimeoutWaiter<Value>? }
    private var continuation: CheckedContinuation<Value, Never>?, timeoutTask: Task<Void, Never>?

    init(
        continuation: CheckedContinuation<Value, Never>,
        timeoutNanoseconds: UInt64? = nil, onTimeout: (@MainActor () -> Value)? = nil
    ) {
        self.continuation = continuation
        if let ns = timeoutNanoseconds, let onTimeout {
            timeoutTask = Task { [weak self] in
                if await (try? Task.sleep(nanoseconds: ns)) != nil { self?.resolve(onTimeout()) }
            }
        }
    }

    func resolve(_ value: Value) {
        guard let cont = continuation else { return }
        continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        cont.resume(returning: value)
    }

    static func run(
        timeout: UInt64, abort: @escaping @MainActor (Bool) -> Value, start: (CancellableTimeoutWaiter<Value>) -> Void
    ) async -> Value {
        let box = Box()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                guard !Task.isCancelled else {
                    cont.resume(returning: abort(false))
                    return
                }
                let waiter = CancellableTimeoutWaiter(
                    continuation: cont, timeoutNanoseconds: timeout, onTimeout: { abort(true) }
                )
                box.waiter = waiter
                start(waiter)
            }
        } onCancel: { Task { @MainActor in box.waiter?.resolve(abort(false)) } }
    }
}

/// A silent first page gets one retry. Ready, disposal and process termination
/// permanently retire this deadline; later recovery uses its own bounded policy.
@MainActor
struct PreviewInitialReadiness {
    typealias Cancellation = @MainActor () -> Void
    typealias Scheduler = @MainActor (UInt64, @escaping @MainActor () -> Void) -> Cancellation
    static let timeoutNanoseconds: UInt64 = 2_500_000_000
    #if os(iOS)
        static let retriesSilentInitialLoadByDefault = true
    #else
        static let retriesSilentInitialLoadByDefault = false
    #endif
    var epoch: UUID?, cancellation: Cancellation?, isFinished = false, requiresRetryProbe = false

    mutating func finish() {
        isFinished = true
        epoch = nil
        let cancel = cancellation
        cancellation = nil
        cancel?()
    }

    static func schedule(after delay: UInt64, fire: @escaping @MainActor () -> Void) -> Cancellation {
        let task = Task { @MainActor in if await (try? Task.sleep(nanoseconds: delay)) != nil { fire() } }
        return { task.cancel() }
    }
}

/// The two compiled content-rule lists for the live preview. `httpsImages` is nil when that
/// list failed to compile; the switch then stays off. `blockAll` nil means the preview
/// cannot be loaded, because there is no network block to fail closed to.
struct PreviewRemoteImageRules {
    let blockAll: WKContentRuleList?, httpsImages: WKContentRuleList?
    func rule(allowingHTTPSImages: Bool) -> WKContentRuleList? {
        allowingHTTPSImages && blockAll != nil ? httpsImages : blockAll
    }
}

/// Compiles the preview's content rules once per process and reuses the on-disk store.
/// `ignore-previous-rules` applies only inside one list, so the https-image exception has to
/// live in the same list as its block and that list is swapped in whole. Installing both
/// lists at once leaves the block in force.
@MainActor
enum PreviewRemoteImageRuleStore {
    private static let blockEntries = #"{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},"#
        + #"{"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}}"#
    /// WebKit rejects `|` in a url-filter ("Disjunctions are not supported yet"), so ws(s)
    /// is a second trigger rather than one alternation. The image exception still ignores
    /// only https images; it does not unblock ws(s).
    static let blockSource = "[\(blockEntries)]"
    static let imagesSource = "[\(blockEntries),"
        + #"{"trigger":{"url-filter":"^https://","resource-type":["image"]},"#
        + #""action":{"type":"ignore-previous-rules"}}]"#
    static var blockIdentifier: String {
        identifier(prefix: "plainsong-preview-block", source: blockSource)
    }

    static var imagesIdentifier: String {
        identifier(prefix: "plainsong-preview-https-images", source: imagesSource)
    }

    /// A changed rule source gets a new store key, so a stale compiled list cannot be reused.
    static func identifier(prefix: String, source: String) -> String {
        "\(prefix)-\(SHA256.hash(data: Data(source.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined())"
    }

    private static var cached: PreviewRemoteImageRules?, inFlight = false, retiredRemoved = false
    private static var protectedIdentifiers: Set<String> = [], waiters: [UUID: (PreviewRemoteImageRules) -> Void] = [:]

    static func cachedRules() -> PreviewRemoteImageRules? {
        cached
    }

    /// Keeps a preview identifier out of the prefix sweep. Tests call this before compile.
    static func protectStoredRules(_ ids: [String]) {
        protectedIdentifiers.formUnion(ids)
    }

    static func unprotectStoredRules(_ ids: [String]) {
        protectedIdentifiers.subtract(ids)
    }

    static func isProtected(_ id: String) -> Bool {
        protectedIdentifiers.contains(id)
    }

    /// Calls `completion` on the main thread. A cached result is delivered immediately.
    /// Compilation stays off the typing path: the first request starts it, and later
    /// requests reuse that result. A result that lacks either list is compiled again
    /// on the next request.
    static func whenReady(_ completion: @escaping (PreviewRemoteImageRules) -> Void) {
        if let cached, cached.httpsImages != nil {
            completion(cached)
            return
        } // BUG-15
        waiters[UUID()] = completion
        startIfNeeded()
    }

    /// BUG-15: observes Task cancellation so cancelled callers never hang if WebKit stalls.
    static func rules() async -> PreviewRemoteImageRules {
        if let cached, cached.httpsImages != nil { return cached }
        guard !Task.isCancelled else { return .init(blockAll: nil, httpsImages: nil) }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if Task.isCancelled {
                    cont.resume(returning: .init(blockAll: nil, httpsImages: nil))
                    return
                }
                waiters[token] = { cont.resume(returning: $0) }
                startIfNeeded()
            }
        } onCancel: {
            Task { @MainActor in waiters.removeValue(forKey: token)?(.init(blockAll: nil, httpsImages: nil)) }
        }
    }

    /// Drops stale preview lists and the retired export list, preserving other features'
    /// namespaces. Current hashes and identifiers registered with `protectStoredRules`
    /// stay available, including lists a parallel test is still using.
    static func removeUnprotectedStaleRules() async {
        let keep: Set = [blockIdentifier, imagesIdentifier]
        let stale = await (WKContentRuleListStore.default().availableIdentifiers() ?? []).filter {
            ($0.hasPrefix("plainsong-preview-") || $0 == "plainsong-export-no-http-v1")
                && !keep.contains($0) && !protectedIdentifiers.contains($0)
        }
        for id in stale where !protectedIdentifiers.contains(id) {
            try? await WKContentRuleListStore.default().removeContentRuleList(forIdentifier: id)
        }
    }

    static func loadRule(identifier: String, source: String) async -> WKContentRuleList? {
        guard let store = WKContentRuleListStore.default() else { return nil }
        if let hit = await withCheckedContinuation({ (cont: CheckedContinuation<WKContentRuleList?, Never>) in
            store.lookUpContentRuleList(forIdentifier: identifier) { rule, _ in cont.resume(returning: rule) }
        }) { return hit }
        return await withCheckedContinuation { cont in
            store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: source) { rule, _ in
                cont.resume(returning: rule)
            }
        }
    }

    private static func startIfNeeded() {
        guard !inFlight else { return }
        inFlight = true
        if !retiredRemoved {
            retiredRemoved = true
            Task { await removeUnprotectedStaleRules() }
        }
        let existingBlock = cached?.blockAll
        Task { @MainActor in
            async let blockTask = existingBlock == nil
                ? loadRule(identifier: blockIdentifier, source: blockSource) : existingBlock
            async let imagesTask = loadRule(identifier: imagesIdentifier, source: imagesSource)
            let block = await blockTask, images = block == nil ? nil : await imagesTask
            let result = PreviewRemoteImageRules(blockAll: block, httpsImages: images)
            inFlight = false
            cached = block == nil ? nil : result
            let pending = Array(waiters.values)
            waiters.removeAll()
            pending.forEach { $0(result) }
        }
    }
}

extension PreviewController {
    /// Terminations in a row without a completed render after which recovery stops, so a
    /// document that crashes WebKit cannot reload forever. A later completed render re-arms it.
    static let maximumConsecutiveRecoveries = 3

    func startInitialReadinessWatchdog() {
        guard retriesSilentInitialLoad, !initialReadiness.isFinished, initialReadiness.epoch == nil else { return }
        let epoch = UUID()
        initialReadiness.epoch = epoch
        let cancel = initialReadinessScheduler(PreviewInitialReadiness.timeoutNanoseconds) { [weak self] in
            guard let self, initialReadiness.epoch == epoch else { return }
            initialReadiness.finish()
            guard !isInvalidated, !isReady, !webContentProcessTerminated, renderDispatch.inFlightRenderID == nil,
                  renderDispatch.lastSent == nil, pendingHTMLExport == nil else { return }
            // No render reached this silent initial page. Keep the queued export's
            // exact ID/continuation, latest source, asset context and scroll barrier.
            initialReadiness.requiresRetryProbe = true
            resetRenderDispatch(keepingPending: true)
            loadPreviewPage(stoppingCurrentLoad: true)
        }
        if initialReadiness.epoch == epoch { initialReadiness.cancellation = cancel } else { cancel() }
    }

    func recoverFromWebContentTermination(resubmitting request: PreviewRenderRequest?) {
        guard recoversFromWebContentTermination, !isInvalidated else { return }
        consecutiveWebContentTerminations += 1
        guard consecutiveWebContentTerminations <= Self.maximumConsecutiveRecoveries else { return }
        if let req = request {
            _ = dispatchRender(change: req.change, baseDir: req.baseDir, assetRootID: req.assetRootID)
        }
        webContentProcessTerminated = false
        loadPreviewPage()
    }

    /// The network layer is updated before JavaScript is told about the new flag, so an
    /// image whose `src` is restored cannot race ahead of the rule that should allow it.
    func enforcedRemoteImageAllowance(_ requested: Bool) -> Bool {
        guard !locksRemoteImagesOff else { return false }
        guard let rules = liveRemoteImageRules else { return requested }
        let allowed = requested && rules.httpsImages != nil, next = rules.rule(allowingHTTPSImages: allowed)
        if activeContentRuleList !== next {
            let ucc = webView.configuration.userContentController, prev = activeContentRuleList
            if let next { ucc.add(next) }
            if let prev { ucc.remove(prev) }
            activeContentRuleList = next
        }
        return allowed
    }

    func beginRemoteImageRecovery(consumeDocumentAttempt: Bool) {
        guard awaitsRemoteImageRules, remoteImageNetworkUnavailable,
              liveRemoteImageRules == nil, !remoteImageRecoveryInFlight else { return }
        if consumeDocumentAttempt {
            let docID = presentedDocumentIdentifier ?? ""
            guard docID != remoteImageRecoveryDocumentID else { return }
            remoteImageRecoveryDocumentID = docID
        }
        remoteImageRecoveryInFlight = true
        (remoteImageRulesLoader ?? PreviewRemoteImageRuleStore.whenReady) { [weak self] rules in
            guard let self else { return }
            remoteImageRecoveryInFlight = false
            guard !isInvalidated, liveRemoteImageRules == nil, remoteImageNetworkUnavailable,
                  rules.blockAll != nil else { return }
            applyCompiledRemoteImageRules(rules)
        }
    }

    /// Completion-handler bridge avoiding mixed Swift-5/6 async `evaluateJavaScript` thunk crashes.
    func evaluateJavaScriptReply(_ script: String) async throws -> Any? {
        @MainActor final class Box { var value: Any? }
        let reply = Box()
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            webView.evaluateJavaScript(script, completionHandler: { res, err in
                if let err { cont.resume(throwing: err) } else {
                    reply.value = res
                    cont.resume()
                }
            })
        }
        return reply.value
    }
}

extension PreviewController: IOSPreviewControlling, PreviewAssetAccessChecking {
    public func render(
        _ snapshot: DocumentSnapshot, identity: IOSDocumentIdentity, assetAccess: PreviewAssetAccessContext?
    ) {
        guard !isInvalidated else { return }
        setPresentedDocumentIdentifier(identity.rawValue.uuidString)
        let install = assetSchemeHandler.updateAuthority(assetAccess)
        if install.reportsMissingDirectoryGrant { emitPreviewEvent(.failed(.unavailable)) }
        let change = DocumentTextChange(
            text: snapshot.text, version: snapshot.version, fileKind: snapshot.fileKind, fileURL: snapshot.fileURL
        )
        exportAssetAccess = assetAccess
        let ctx = Self.grantedAssetContext(fileURL: snapshot.fileURL, access: assetAccess)
        _ = prepareRender(change, session: nil, identity: identity, assetContext: ctx, assetRootID: install.token)
    }

    public func setRemoteImagesAllowed(_ allowed: Bool) {
        setAllowsRemoteImages(allowed)
    }

    public func scrollToLine(_ line: Int) {
        scrollToLine(line, animated: false)
    }

    public func isCurrent(_ context: PreviewAssetAccessContext) -> Bool {
        assetSchemeHandler.isCurrent(context)
    }

    public func observe(_ handler: @escaping @MainActor (IOSPreviewEvent) -> Void) -> any IOSObservation {
        let obs = eventHub.add(handler)
        if remoteImageNetworkUnavailable { handler(.contentRuleUnavailable) }
        return obs
    }

    func emitPreviewEvent(_ event: IOSPreviewEvent) {
        if !isInvalidated { eventHub.emit(event) }
    }

    nonisolated static func assetContext(fileURL: URL?, workspaceRootURL: URL?) -> PreviewAssetContext {
        guard let url = fileURL?.standardizedFileURL else {
            return .init(allowedRoot: workspaceRootURL?.standardizedFileURL, baseDir: nil)
        }
        let parent = url.deletingLastPathComponent().standardizedFileURL
        guard let root = workspaceRootURL?.standardizedFileURL, AssetContainment.isContained(
            path: url.resolvingSymlinksInPath().path(percentEncoded: false),
            within: AssetContainment.directoryPath(root.resolvingSymlinksInPath())
        ) else { return .init(allowedRoot: parent, baseDir: nil) }
        return .init(allowedRoot: root, baseDir: AssetContainment.pathRelative(of: parent, to: root))
    }

    /// Directory authority comes only from the supplied grant. A nil grant does not
    /// promote the file parent into an asset root.
    nonisolated static func grantedAssetContext(
        fileURL: URL?, access: PreviewAssetAccessContext?
    ) -> PreviewAssetContext {
        guard let access else { return .init(allowedRoot: nil, baseDir: nil) }
        let parent = fileURL?.standardizedFileURL.deletingLastPathComponent()
        let base = parent.flatMap { AssetContainment.pathRelative(of: $0, to: access.allowedRoot) }
        return .init(allowedRoot: access.allowedRoot, baseDir: base)
    }
}

@MainActor
final class PreviewEventHub {
    private final class Token: IOSObservation {
        var onCancel: (@MainActor () -> Void)?
        func cancel() {
            onCancel?()
            onCancel = nil
        }
    }

    private var handlers: [ObjectIdentifier: @MainActor (IOSPreviewEvent) -> Void] = [:], invalidated = false
    var observationCount: Int {
        handlers.count
    }

    func add(_ handler: @escaping @MainActor (IOSPreviewEvent) -> Void) -> any IOSObservation {
        let token = Token()
        guard !invalidated else { return token }
        let key = ObjectIdentifier(token)
        handlers[key] = handler
        token.onCancel = { [weak self] in self?.handlers.removeValue(forKey: key) }
        return token
    }

    func emit(_ event: IOSPreviewEvent) {
        handlers.values.forEach { $0(event) }
    }

    /// An invalidated controller emits nothing, so it drops the handlers and whatever
    /// they captured instead of holding them until each observer cancels.
    func invalidate() {
        invalidated = true
        handlers.removeAll()
    }
}
