import Combine
import Foundation
import MarkdownCore
import os
@preconcurrency import WebKit

struct PreviewProvenance {
    let renderID: Int?
    let version: Int?
    let identity: IOSDocumentIdentity?
}

private struct InitialRuleResolution {
    let rules: PreviewRemoteImageRules?
    let installed: WKContentRuleList?
    let awaits: Bool
}

@MainActor
public final class PreviewController: NSObject, ObservableObject {
    @Published public internal(set) var isReady = false
    @Published public private(set) var remoteImageNetworkUnavailable = false

    public let webView: WKWebView
    public var onPreviewScrolled: ((Int) -> Void)?
    public var onLinkClicked: ((String) -> Void)?
    public var onCheckboxToggled: ((Int, Bool, Int, DocumentSession) -> Void)?
    public var renderTimingObserver: (@MainActor (PreviewRenderTiming) -> Void)?

    var renderCompletionObserver: ((RenderCompletePayload) -> Void)?
    var externalURLOpenerOverrideForTesting: (@MainActor (URL) -> Void)?
    var onNavigationDecisionForTesting: (@MainActor (URL?, WKNavigationActionPolicy) -> Void)?
    var readinessProbeOverrideForTesting: (@MainActor (@escaping @MainActor (Any?) -> Void) -> Void)?
    var bridgeTransportOverrideForTesting: (@MainActor (BridgeMessage, (@MainActor (Bool) -> Void)?) -> Void)?
    var exportPDFCaptureWillCaptureHook: (@MainActor (Int) async throws -> Void)?
    var exportPDFPageJoiner: (@Sendable ([Data], [CGFloat]) throws -> (data: Data, pageScales: [CGFloat]))?

    let assetSchemeHandler: AssetURLSchemeHandler
    let eventHub = PreviewEventHub()
    private let scriptMessageProxy: ScriptMessageProxy
    let teardown = PreviewTeardownBag()
    let previewIndexURL: URL?
    let initialReadinessScheduler: PreviewInitialReadiness.Scheduler
    let retriesSilentInitialLoad: Bool
    let pageLoadOverrideForTesting: (@MainActor (WKWebView, URL?) -> WKNavigation?)?
    let recoversFromWebContentTermination: Bool
    let locksRemoteImagesOff: Bool
    let awaitsRemoteImageRules: Bool
    let remoteImageRulesLoader: (@MainActor (@escaping (PreviewRemoteImageRules) -> Void) -> Void)?

    var initialReadiness = PreviewInitialReadiness()
    var pageLoadGeneration = UUID()
    var currentPageNavigation: WKNavigation?
    var renderDispatch = PreviewRenderDispatch()
    var renderWatchdogNanoseconds: UInt64 = 2_000_000_000
    var lastSubmittedRender: PreviewRenderSubmission?
    var assetContextCache: PreviewAssetContextCacheEntry?
    var viewportScrollQueue = PreviewViewportScrollQueue()
    var scrollDeliveryState = PreviewScrollDeliveryState()
    var presentedDocumentIdentifier: String?
    var consecutiveWebContentTerminations = 0
    var nextExportID = 0
    var exportSourceText = ""
    var exportTimeoutNanoseconds: UInt64 = 15_000_000_000
    var pdfPieceCapture = ExportPDFPieceCapture()
    var pendingHTMLExport: PendingHTMLExport?
    var pendingExportRender: PendingExportRender?
    var liveRemoteImageRules: PreviewRemoteImageRules?
    var activeContentRuleList: WKContentRuleList?
    var remoteImageRecoveryInFlight = false
    var remoteImageRecoveryDocumentID: String?
    var didScheduleInitialRemoteImageRecovery = false
    var exportAssetRootURL: URL?
    var exportAssetAccess: PreviewAssetAccessContext?

    weak var checkboxSession: DocumentSession?
    var checkboxRenderID: Int?
    var checkboxVersion: Int?
    var iosDocumentIdentity: IOSDocumentIdentity?
    private var nextRenderID = 0
    private(set) var isInvalidated = false
    var webContentProcessTerminated = false
    private(set) var theme = "system"
    private(set) var allowRemoteImages = false
    private(set) var lineBreaks = PreviewLineBreaks.standard
    private(set) var workspaceAssetRootURL: URL?

    override public convenience init() {
        self.init(previewIndexURL: Self.defaultPreviewIndexURL(), recoversFromWebContentTermination: true)
    }

    init(
        previewIndexURL: URL?,
        contentRuleList: WKContentRuleList? = nil,
        websiteDataStore: WKWebsiteDataStore? = nil,
        assetReader: (any PreviewAssetReading)? = nil,
        recoversFromWebContentTermination: Bool = false,
        retriesSilentInitialLoad: Bool = PreviewInitialReadiness.retriesSilentInitialLoadByDefault,
        initialReadinessScheduler: @escaping PreviewInitialReadiness.Scheduler = PreviewInitialReadiness.schedule,
        pageLoadOverrideForTesting: (@MainActor (WKWebView, URL?) -> WKNavigation?)? = nil,
        remoteImageRules: PreviewRemoteImageRules? = nil,
        locksRemoteImagesOff: Bool = false,
        remoteImageRulesLoader: (@MainActor (@escaping (PreviewRemoteImageRules) -> Void) -> Void)? = nil
    ) {
        let resolved = Self.resolveInitialRules(
            contentRuleList: contentRuleList, remoteImageRules: remoteImageRules,
            remoteImageRulesLoader: remoteImageRulesLoader
        )
        let schemeHandler = AssetURLSchemeHandler()
        let proxy = ScriptMessageProxy()
        #if os(macOS)
            schemeHandler.installReader(assetReader ?? DirectPreviewAssetReader())
        #else
            if let assetReader { schemeHandler.installReader(assetReader) }
        #endif
        let configuration = Self.webViewConfiguration(
            assetSchemeHandler: schemeHandler, bridgeHandler: proxy,
            contentRuleList: resolved.installed, websiteDataStore: websiteDataStore
        )
        webView = WKWebView(frame: .zero, configuration: configuration)
        assetSchemeHandler = schemeHandler
        scriptMessageProxy = proxy
        self.previewIndexURL = previewIndexURL?.standardizedFileURL
        self.recoversFromWebContentTermination = recoversFromWebContentTermination
        self.initialReadinessScheduler = initialReadinessScheduler
        self.retriesSilentInitialLoad = retriesSilentInitialLoad
        self.pageLoadOverrideForTesting = pageLoadOverrideForTesting
        liveRemoteImageRules = resolved.rules
        activeContentRuleList = resolved.installed
        self.locksRemoteImagesOff = locksRemoteImagesOff
        self.remoteImageRulesLoader = remoteImageRulesLoader
        awaitsRemoteImageRules = resolved.awaits
        let blockListMissing = !resolved.awaits && contentRuleList == nil && resolved.installed == nil
        super.init()

        proxy.delegate = self
        webView.navigationDelegate = self
        PreviewPlatform.configureTransparentBackground(webView)
        schemeHandler.onCurrentFailure = { [weak self] failure in self?.emitPreviewEvent(.failed(failure)) }
        if blockListMissing {
            reportRemoteImageNetworkUnavailable()
        } else if resolved.awaits {
            loadRemoteImageRules { [weak self] rules in self?.applyCompiledRemoteImageRules(rules) }
        } else {
            loadPreviewPage()
            startInitialReadinessWatchdog()
        }
    }

    /// BUG-10 fix: cancels tracked background tasks and invalidates scheme reads if released without `invalidate()`.
    deinit {
        assetSchemeHandler.invalidateReads()
        teardown.cancelAll()
    }

    private static func resolveInitialRules(
        contentRuleList: WKContentRuleList?,
        remoteImageRules: PreviewRemoteImageRules?,
        remoteImageRulesLoader: (@MainActor (@escaping (PreviewRemoteImageRules) -> Void) -> Void)?
    ) -> InitialRuleResolution {
        if let contentRuleList { return .init(rules: nil, installed: contentRuleList, awaits: false) }
        if let remoteImageRules { return .init(
            rules: remoteImageRules,
            installed: remoteImageRules.blockAll,
            awaits: false
        ) }
        if remoteImageRulesLoader == nil, let cached = PreviewRemoteImageRuleStore.cachedRules() {
            return .init(rules: cached, installed: cached.blockAll, awaits: false)
        }
        return .init(rules: nil, installed: nil, awaits: true)
    }

    func nextAllocatedRenderID() -> Int {
        let renderID = nextRenderID
        nextRenderID += 1
        return renderID
    }

    func markInvalidated() {
        isInvalidated = true
    }

    func clearScriptMessageDelegate() {
        scriptMessageProxy.delegate = nil
    }

    func setThemeFlag(_ value: String) {
        theme = value
    }

    func setLineBreaksFlag(_ value: PreviewLineBreaks) {
        lineBreaks = value
    }

    func setWorkspaceAssetRootFlag(_ value: URL?) {
        workspaceAssetRootURL = value
    }

    func setRemoteImageNetworkUnavailableFlag(_ value: Bool) {
        remoteImageNetworkUnavailable = value
    }

    func setAllowRemoteImagesFlag(_ value: Bool) {
        allowRemoteImages = value
    }
}

extension PreviewController {
    public func installAssetReader(_ reader: any PreviewAssetReading) {
        assetSchemeHandler.installReader(reader)
    }

    public func observe(_ session: DocumentSession, debounceNanoseconds: UInt64 = 150_000_000) async {
        var pendingTask: Task<Void, Never>?
        defer { pendingTask?.cancel() }
        for await change in session.textChanges() {
            pendingTask?.cancel()
            pendingTask = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: debounceNanoseconds) } catch { return }
                guard !Task.isCancelled else { return }
                self?.render(change, for: session)
            }
        }
    }

    public func render(_ change: DocumentTextChange, for session: DocumentSession? = nil) {
        if let session, isAlreadySubmitted(change, session: session) { return }
        _ = submitRender(change, session: session)
    }

    @discardableResult
    func renderForTesting(_ change: DocumentTextChange) -> Int {
        submitRender(change)
    }

    func submitRender(_ change: DocumentTextChange, session: DocumentSession? = nil) -> Int {
        guard !isInvalidated else { return -1 }
        let context = cachedAssetContext(fileURL: change.fileURL)
        let rootID = assetSchemeHandler.updateAllowedRoot(context.allowedRoot)
        exportAssetAccess = nil
        return prepareRender(change, session: session, identity: nil, assetContext: context, assetRootID: rootID)
    }

    func prepareIOSRender(
        _ snapshot: DocumentSnapshot,
        identity: IOSDocumentIdentity,
        assetAccess: PreviewAssetAccessContext?
    ) {
        guard !isInvalidated else { return }
        setPresentedDocumentIdentifier(identity.rawValue.uuidString)
        let install = assetSchemeHandler.updateAuthority(assetAccess)
        if install.reportsMissingDirectoryGrant { emitPreviewEvent(.failed(.unavailable)) }
        let change = DocumentTextChange(
            text: snapshot.text, version: snapshot.version, fileKind: snapshot.fileKind, fileURL: snapshot.fileURL
        )
        exportAssetAccess = assetAccess
        _ = prepareRender(
            change, session: nil, identity: identity,
            assetContext: Self.grantedAssetContext(fileURL: snapshot.fileURL, access: assetAccess),
            assetRootID: install.token
        )
    }

    func prepareRender(
        _ change: DocumentTextChange,
        session: DocumentSession?,
        identity: IOSDocumentIdentity?,
        assetContext: PreviewAssetContext,
        assetRootID: String
    ) -> Int {
        guard !isInvalidated else { return -1 }
        recoverRemoteImageNetworkPolicyIfNeeded()
        exportSourceText = change.text
        exportAssetRootURL = assetContext.allowedRoot
        failPendingExportWork(reason: "render-superseded")
        let renderID = nextAllocatedRenderID()
        checkboxSession = session
        checkboxRenderID = renderID
        checkboxVersion = change.version
        iosDocumentIdentity = identity
        lastSubmittedRender = session.map { renderSubmission(change, session: $0, renderID: renderID) }
        scrollDeliveryState.registerRender(
            renderID,
            documentIdentifier: presentedDocumentIdentifier ?? change.fileURL?.standardizedFileURL.absoluteString
        )
        enqueueRender(PreviewRenderRequest(
            change: change, renderID: renderID, baseDir: assetContext.baseDir, assetRootID: assetRootID
        ))
        return renderID
    }

    public func invalidate() {
        guard !isInvalidated else { return }
        markInvalidated()
        finishInitialReadinessWatchdog()
        invalidatePageReadiness()
        isReady = false
        resetRenderDispatch(keepingPending: false)
        viewportScrollQueue.reset()
        exportSourceText = ""
        exportAssetRootURL = nil
        exportAssetAccess = nil
        scrollDeliveryState.failPendingDelivery()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "bridge")
        clearScriptMessageDelegate()
        onPreviewScrolled = nil
        onLinkClicked = nil
        onCheckboxToggled = nil
        renderCompletionObserver = nil
        iosDocumentIdentity = nil
        eventHub.invalidate()
        assetSchemeHandler.invalidateReads()
        teardown.cancelAll()
        failPendingExportWork(reason: "invalidated")
        failPendingExportPDFPiece()
    }

    func shutdownForTesting() {
        invalidate()
    }

    var previewProvenanceForTesting: PreviewProvenance {
        PreviewProvenance(renderID: checkboxRenderID, version: checkboxVersion, identity: iosDocumentIdentity)
    }

    func resubmitRender(_ request: PreviewRenderRequest) {
        guard !isInvalidated else { return }
        let renderID = nextAllocatedRenderID()
        checkboxRenderID = renderID
        lastSubmittedRender = checkboxSession.map { renderSubmission(request.change, session: $0, renderID: renderID) }
        scrollDeliveryState.registerRender(
            renderID,
            documentIdentifier: presentedDocumentIdentifier
                ?? request.change.fileURL?.standardizedFileURL.absoluteString
        )
        enqueueRender(PreviewRenderRequest(
            change: request.change, renderID: renderID, baseDir: request.baseDir, assetRootID: request.assetRootID
        ))
    }

    func applyCompiledRemoteImageRules(_ rules: PreviewRemoteImageRules) {
        guard !isInvalidated, liveRemoteImageRules == nil else { return }
        guard rules.blockAll != nil else { reportRemoteImageNetworkUnavailable(); return }
        liveRemoteImageRules = rules
        let allowed = allowRemoteImages && rules.httpsImages != nil
        setAllowRemoteImagesFlag(allowed)
        guard let rule = rules.rule(allowingHTTPSImages: allowed) else {
            reportRemoteImageNetworkUnavailable(); return
        }
        webView.configuration.userContentController.add(rule)
        activeContentRuleList = rule
        setRemoteImageNetworkUnavailableFlag(false)
        loadPreviewPage()
        startInitialReadinessWatchdog()
    }

    func reportRemoteImageNetworkUnavailable() {
        setRemoteImageNetworkUnavailableFlag(true)
        emitPreviewEvent(.contentRuleUnavailable)
        scheduleInitialRemoteImageRecoveryIfNeeded()
    }

    func loadPreviewPage(stoppingCurrentLoad: Bool = false) {
        guard activeContentRuleList != nil, !remoteImageNetworkUnavailable else { return }
        pageLoadGeneration = UUID()
        currentPageNavigation = nil
        if stoppingCurrentLoad { webView.stopLoading() }
        if let override = pageLoadOverrideForTesting {
            currentPageNavigation = override(webView, previewIndexURL)
        } else if let indexURL = previewIndexURL {
            currentPageNavigation = webView.loadFileURL(
                indexURL, allowingReadAccessTo: indexURL.deletingLastPathComponent()
            )
        } else {
            currentPageNavigation = webView.loadHTMLString(
                "<!doctype html><meta charset=\"utf-8\"><main id=\"preview-root\"></main>"
                    + "<script>window.PlainsongBridge={receive:function(){}}</script>",
                baseURL: nil
            )
        }
    }

    func invalidatePageReadiness() {
        pageLoadGeneration = UUID(); currentPageNavigation = nil
    }

    func reloadPreviewPageAfterTermination() {
        webContentProcessTerminated = false; loadPreviewPage()
    }

    func sendPreviewSettings() {
        guard isReady else { return }
        send(.setTheme(SetThemePayload(theme: theme, allowRemoteImages: allowRemoteImages)))
    }
}
