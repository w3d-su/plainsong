import CryptoKit
import Foundation
@preconcurrency import WebKit

struct PreviewRemoteImageRules {
    let blockAll: WKContentRuleList?
    let httpsImages: WKContentRuleList?

    func rule(allowingHTTPSImages: Bool) -> WKContentRuleList? {
        allowingHTTPSImages && blockAll != nil ? httpsImages : blockAll
    }
}

@MainActor
enum PreviewRemoteImageRuleStore {
    static let blockSource = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},"#
        + #"{"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}}]"#
    static let imagesSource = #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},"#
        + #"{"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},"#
        + #"{"trigger":{"url-filter":"^https://","resource-type":["image"]},"#
        + #""action":{"type":"ignore-previous-rules"}}]"#

    static var blockIdentifier: String {
        identifier(prefix: "plainsong-preview-block", source: blockSource)
    }

    static var imagesIdentifier: String {
        identifier(prefix: "plainsong-preview-https-images", source: imagesSource)
    }

    static func identifier(prefix: String, source: String) -> String {
        let hex = SHA256.hash(data: Data(source.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return "\(prefix)-\(hex)"
    }

    private static var cached: PreviewRemoteImageRules?
    private static var inFlight = false
    private static var retiredRemoved = false
    private static var protectedIdentifiers: Set<String> = []
    private static var waiters: [UUID: (PreviewRemoteImageRules) -> Void] = [:]

    static func cachedRules() -> PreviewRemoteImageRules? {
        cached
    }

    static func whenReady(_ completion: @escaping (PreviewRemoteImageRules) -> Void) {
        // BUG-15: retry compiling `httpsImages` if it transiently failed earlier while `blockAll` succeeded.
        if let cached, cached.httpsImages != nil {
            completion(cached)
            return
        }
        let token = UUID()
        waiters[token] = completion
        startIfNeeded()
    }

    /// BUG-15: observes Task cancellation so cancelled callers never hang if WebKit stalls.
    static func rules() async -> PreviewRemoteImageRules {
        if let cached, cached.httpsImages != nil { return cached }
        guard !Task.isCancelled else { return PreviewRemoteImageRules(blockAll: nil, httpsImages: nil) }
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: PreviewRemoteImageRules(blockAll: nil, httpsImages: nil))
                    return
                }
                waiters[token] = { continuation.resume(returning: $0) }
                startIfNeeded()
            }
        } onCancel: {
            Task { @MainActor in
                if let waiter = waiters.removeValue(forKey: token) {
                    waiter(PreviewRemoteImageRules(blockAll: nil, httpsImages: nil))
                }
            }
        }
    }

    static func protectStoredRules(_ identifiers: [String]) {
        protectedIdentifiers.formUnion(identifiers)
    }

    static func unprotectStoredRules(_ identifiers: [String]) {
        protectedIdentifiers.subtract(identifiers)
    }

    static func isProtected(_ identifier: String) -> Bool {
        protectedIdentifiers.contains(identifier)
    }

    static func removeUnprotectedStaleRules() async {
        let identifiers = await WKContentRuleListStore.default().availableIdentifiers()
        let keep: Set = [blockIdentifier, imagesIdentifier]
        let legacy: Set = ["plainsong-export-no-http-v1"]
        let stale = (identifiers ?? []).filter { id in
            (id.hasPrefix("plainsong-preview-") || legacy.contains(id))
                && !keep.contains(id) && !protectedIdentifiers.contains(id)
        }
        for id in stale where !protectedIdentifiers.contains(id) {
            try? await WKContentRuleListStore.default().removeContentRuleList(forIdentifier: id)
        }
    }

    static func loadRule(identifier: String, source: String) async -> WKContentRuleList? {
        guard let store = WKContentRuleListStore.default() else { return nil }
        if let existing = await withCheckedContinuation({ (cont: CheckedContinuation<WKContentRuleList?, Never>) in
            store.lookUpContentRuleList(forIdentifier: identifier) { rule, _ in cont.resume(returning: rule) }
        }) {
            return existing
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<WKContentRuleList?, Never>) in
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
            // Compile both rule lists in parallel (or only retry `imagesSource` if `blockAll` is cached).
            async let blockTask = existingBlock == nil
                ? loadRule(identifier: blockIdentifier, source: blockSource) : existingBlock
            async let imagesTask = loadRule(identifier: imagesIdentifier, source: imagesSource)
            let block = await blockTask
            let images = block == nil ? nil : await imagesTask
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
    func enforcedRemoteImageAllowance(_ requested: Bool) -> Bool {
        guard !locksRemoteImagesOff else { return false }
        guard let liveRemoteImageRules else { return requested }
        let allowed = requested && liveRemoteImageRules.httpsImages != nil
        swapRemoteImageRule(liveRemoteImageRules.rule(allowingHTTPSImages: allowed))
        return allowed
    }

    func swapRemoteImageRule(_ next: WKContentRuleList?) {
        let controller = webView.configuration.userContentController
        guard activeContentRuleList !== next else { return }
        let previous = activeContentRuleList
        if let next { controller.add(next) }
        if let previous { controller.remove(previous) }
        activeContentRuleList = next
    }

    func loadRemoteImageRules(_ completion: @escaping (PreviewRemoteImageRules) -> Void) {
        if let remoteImageRulesLoader { remoteImageRulesLoader(completion) } else {
            PreviewRemoteImageRuleStore.whenReady(completion)
        }
    }

    func scheduleInitialRemoteImageRecoveryIfNeeded() {
        guard awaitsRemoteImageRules, liveRemoteImageRules == nil, !didScheduleInitialRemoteImageRecovery else {
            return
        }
        didScheduleInitialRemoteImageRecovery = true
        Task { @MainActor [weak self] in
            self?.beginRemoteImageRecovery(consumeDocumentAttempt: false)
        }
    }

    func recoverRemoteImageNetworkPolicyIfNeeded() {
        beginRemoteImageRecovery(consumeDocumentAttempt: true)
    }

    private func beginRemoteImageRecovery(consumeDocumentAttempt: Bool) {
        guard awaitsRemoteImageRules, remoteImageNetworkUnavailable,
              liveRemoteImageRules == nil, !remoteImageRecoveryInFlight
        else { return }
        if consumeDocumentAttempt {
            let documentID = presentedDocumentIdentifier ?? ""
            guard documentID != remoteImageRecoveryDocumentID else { return }
            remoteImageRecoveryDocumentID = documentID
        }
        remoteImageRecoveryInFlight = true
        loadRemoteImageRules { [weak self] rules in
            guard let self else { return }
            remoteImageRecoveryInFlight = false
            guard !isInvalidated, liveRemoteImageRules == nil, remoteImageNetworkUnavailable,
                  rules.blockAll != nil
            else { return }
            applyCompiledRemoteImageRules(rules)
        }
    }
}
