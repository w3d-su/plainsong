import Foundation
@testable import PreviewKit
@preconcurrency import WebKit

@MainActor
extension PreviewRemoteImageRuleStore {
    static func makeRules(
        blockSource: String,
        imagesSource: String
    ) async -> (rules: PreviewRemoteImageRules, identifiers: [String]) {
        let token = UUID().uuidString
        let blockID = "plainsong-preview-test-block-\(token)"
        let imagesID = "plainsong-preview-test-images-\(token)"
        protectStoredRules([blockID, imagesID])
        async let block = loadRule(identifier: blockID, source: blockSource)
        async let images = loadRule(identifier: imagesID, source: imagesSource)
        let blockRule = await block
        let imagesRule = blockRule == nil ? nil : await images
        return (PreviewRemoteImageRules(blockAll: blockRule, httpsImages: imagesRule), [blockID, imagesID])
    }

    static func removeStoredRules(identifiers: [String], force: Bool = false) {
        for id in identifiers where force || !isProtected(id) {
            WKContentRuleListStore.default()?.removeContentRuleList(forIdentifier: id) { _ in }
        }
    }

    static func storeRuleForTesting(identifier: String, source: String) async -> WKContentRuleList? {
        await loadRule(identifier: identifier, source: source)
    }

    static func lookupStoredRule(identifier: String) async -> WKContentRuleList? {
        guard let store = WKContentRuleListStore.default() else { return nil }
        return await withCheckedContinuation { cont in
            store.lookUpContentRuleList(forIdentifier: identifier) { rule, _ in
                cont.resume(returning: rule)
            }
        }
    }
}
