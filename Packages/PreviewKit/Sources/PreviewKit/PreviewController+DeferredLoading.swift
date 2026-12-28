import Foundation
@preconcurrency import WebKit

public extension PreviewController {
    /// Creates a preview controller with an optional deferred first page load.
    /// A deferred controller does not navigate to the bundled page until `activate()` is called.
    convenience init(loadImmediately: Bool, persistentWebsiteData: Bool = true) {
        self.init(
            previewIndexURL: Self.defaultPreviewIndexURL(),
            websiteDataStore: persistentWebsiteData ? .default() : .nonPersistent(),
            recoversFromWebContentTermination: true, loadImmediately: loadImmediately
        )
    }

    /// Starts the first preview navigation once the preview pane is actually needed.
    /// Repeated calls are intentionally idempotent.
    func activate() {
        beginInitialPageLoad()
    }

    func beginInitialPageLoad() {
        guard !isInvalidated, !isPageLoadActivated else { return }
        isPageLoadActivated = true
        if awaitsRemoteImageRules, liveRemoteImageRules == nil {
            loadRemoteImageRules { [weak self] rules in self?.applyCompiledRemoteImageRules(rules) }
        } else if activeContentRuleList != nil, !remoteImageNetworkUnavailable {
            loadPreviewPage()
            startInitialReadinessWatchdog()
        }
    }
}
