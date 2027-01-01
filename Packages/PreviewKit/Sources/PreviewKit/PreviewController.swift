import Combine
import Foundation
import MarkdownCore
import os
@preconcurrency import WebKit
#if os(macOS)
    import AppKit
#endif

struct PreviewProvenance { let renderID: Int?, version: Int?, identity: IOSDocumentIdentity? }

@MainActor
public final class PreviewController: NSObject, ObservableObject {
    @Published public internal(set) var isReady = false
    @Published public internal(set) var remoteImageNetworkUnavailable = false

    public let webView: WKWebView
    public var onPreviewScrolled: ((Int) -> Void)?, onLinkClicked: ((String) -> Void)?
    public var onCheckboxToggled: ((Int, Bool, Int, DocumentSession) -> Void)?
    /// Diagnostics only: reports each render JavaScript completed, with the time it was
    /// handed to JavaScript. Nil outside a measurement, so a render pays one comparison.
    public var renderTimingObserver: (@MainActor (PreviewRenderTiming) -> Void)?

    var renderCompletionObserver: ((RenderCompletePayload) -> Void)?
    var externalURLOpenerOverrideForTesting: (@MainActor (URL) -> Void)?
    var onNavigationDecisionForTesting: (@MainActor (URL?, WKNavigationActionPolicy) -> Void)?
    var readinessProbeOverrideForTesting: (@MainActor (@escaping @MainActor (Any?) -> Void) -> Void)?
    var bridgeTransportOverrideForTesting: (@MainActor (BridgeMessage, (@MainActor (Bool) -> Void)?) -> Void)?
    /// Test seam for `captureExportPDF`: invoked with the page index before each page
    /// capture so hosted tests can inject errors, cancellation, or record weak refs.
    var exportPDFCaptureWillCaptureHook: (@MainActor (Int) async throws -> Void)?
    var exportPDFPageJoiner: (@Sendable ([Data], [CGFloat]) throws -> (data: Data, pageScales: [CGFloat]))?

    let assetSchemeHandler: AssetURLSchemeHandler, eventHub = PreviewEventHub()
    let watchdogLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    let scriptMessageProxy: ScriptMessageProxy, previewIndexURL: URL?
    let initialReadinessScheduler: PreviewInitialReadiness.Scheduler
    let retriesSilentInitialLoad: Bool, recoversFromWebContentTermination: Bool
    let locksRemoteImagesOff: Bool, awaitsRemoteImageRules: Bool
    let pageLoadOverrideForTesting: (@MainActor (WKWebView, URL?) -> WKNavigation?)?
    /// Test seam. Production compiles through `PreviewRemoteImageRuleStore`.
    let remoteImageRulesLoader: (@MainActor (@escaping (PreviewRemoteImageRules) -> Void) -> Void)?
    var isPageLoadActivated = false

    var initialReadiness = PreviewInitialReadiness(), pageLoadGeneration = UUID(), currentPageNavigation: WKNavigation?
    var renderDispatch = PreviewRenderDispatch(), renderWatchdogNanoseconds: UInt64 = 2_000_000_000
    var lastSubmittedRender: PreviewRenderSubmission?, assetContextCache: PreviewAssetContextCacheEntry?
    var scrollDeliveryState = PreviewScrollDeliveryState(), presentedDocumentIdentifier: String?
    var consecutiveWebContentTerminations = 0, nextExportID = 0, exportSourceText = ""
    var exportTimeoutNanoseconds: UInt64 = 15_000_000_000, pdfPieceCapture = ExportPDFPieceCapture()
    var pendingHTMLExport: PendingHTMLExport?, pendingExportRender: PendingExportRender?, exportAssetRootURL: URL?
    var exportAssetAccess: PreviewAssetAccessContext?, liveRemoteImageRules: PreviewRemoteImageRules?
    var activeContentRuleList: WKContentRuleList?, remoteImageRecoveryInFlight = false
    var remoteImageRecoveryDocumentID: String?, didScheduleInitialRemoteImageRecovery = false
    weak var checkboxSession: DocumentSession?
    var checkboxRenderID: Int?, checkboxVersion: Int?, iosDocumentIdentity: IOSDocumentIdentity?
    private var nextRenderID = 0
    var isInvalidated = false, webContentProcessTerminated = false, allowRemoteImages = false
    var theme = "system", lineBreaks = PreviewLineBreaks.standard, workspaceAssetRootURL: URL?

    override public convenience init() {
        self.init(
            previewIndexURL: Self.defaultPreviewIndexURL(), recoversFromWebContentTermination: true,
            loadImmediately: true
        )
    }

    init(
        previewIndexURL: URL?, contentRuleList: WKContentRuleList? = nil, websiteDataStore: WKWebsiteDataStore? = nil,
        assetReader: (any PreviewAssetReading)? = nil, recoversFromWebContentTermination: Bool = false,
        retriesSilentInitialLoad: Bool = PreviewInitialReadiness.retriesSilentInitialLoadByDefault,
        initialReadinessScheduler: @escaping PreviewInitialReadiness.Scheduler = PreviewInitialReadiness.schedule,
        pageLoadOverrideForTesting: (@MainActor (WKWebView, URL?) -> WKNavigation?)? = nil,
        remoteImageRules: PreviewRemoteImageRules? = nil, locksRemoteImagesOff: Bool = false,
        remoteImageRulesLoader: (@MainActor (@escaping (PreviewRemoteImageRules) -> Void) -> Void)? = nil,
        loadImmediately: Bool = true
    ) {
        let cached = remoteImageRulesLoader == nil ? PreviewRemoteImageRuleStore.cachedRules() : nil
        let initRules = contentRuleList == nil ? (remoteImageRules ?? cached) : nil
        let installed = contentRuleList ?? initRules?.blockAll
        let awaits = contentRuleList == nil && remoteImageRules == nil && cached == nil
        let schemeHandler = AssetURLSchemeHandler(), proxy = ScriptMessageProxy()
        #if os(macOS)
            schemeHandler.installReader(assetReader ?? DirectPreviewAssetReader())
        #else
            if let assetReader { schemeHandler.installReader(assetReader) }
        #endif
        let config = Self.webViewConfiguration(
            assetSchemeHandler: schemeHandler, bridgeHandler: proxy,
            contentRuleList: installed, websiteDataStore: websiteDataStore
        )
        webView = WKWebView(frame: .zero, configuration: config)
        assetSchemeHandler = schemeHandler
        scriptMessageProxy = proxy
        self.previewIndexURL = previewIndexURL?.standardizedFileURL
        self.recoversFromWebContentTermination = recoversFromWebContentTermination
        self.initialReadinessScheduler = initialReadinessScheduler
        self.retriesSilentInitialLoad = retriesSilentInitialLoad
        self.pageLoadOverrideForTesting = pageLoadOverrideForTesting
        liveRemoteImageRules = initRules
        activeContentRuleList = installed
        awaitsRemoteImageRules = awaits
        self.locksRemoteImagesOff = locksRemoteImagesOff
        self.remoteImageRulesLoader = remoteImageRulesLoader
        super.init()
        proxy.delegate = self
        webView.navigationDelegate = self
        #if os(macOS)
            webView.underPageBackgroundColor = .clear
            webView.wantsLayer = true
            webView.layer?.backgroundColor = NSColor.clear.cgColor
        #else
            webView.isOpaque = false
            webView.backgroundColor = .clear
            webView.scrollView.backgroundColor = .clear
            webView.underPageBackgroundColor = .clear
        #endif
        schemeHandler.onCurrentFailure = { [weak self] in self?.emitPreviewEvent(.failed($0)) }
        if !awaits, contentRuleList == nil, installed == nil {
            reportRemoteImageNetworkUnavailable()
        } else if loadImmediately {
            beginInitialPageLoad()
        }
    }

    public convenience init(loadImmediately: Bool, persistentWebsiteData: Bool = true) {
        self.init(
            previewIndexURL: Self.defaultPreviewIndexURL(),
            websiteDataStore: persistentWebsiteData ? .default() : .nonPersistent(),
            recoversFromWebContentTermination: true, loadImmediately: loadImmediately
        )
    }

    public func activate() {
        beginInitialPageLoad()
    }

    func beginInitialPageLoad() {
        guard !isInvalidated, !isPageLoadActivated else { return }
        isPageLoadActivated = true
        if awaitsRemoteImageRules, liveRemoteImageRules == nil {
            let load = remoteImageRulesLoader ?? PreviewRemoteImageRuleStore.whenReady
            load { [weak self] in self?.applyCompiledRemoteImageRules($0) }
        } else if activeContentRuleList != nil, !remoteImageNetworkUnavailable {
            loadPreviewPage()
            startInitialReadinessWatchdog()
        }
    }

    /// BUG-10: cancels tracked watchdog and invalidates scheme reads if released without `invalidate()`.
    deinit {
        assetSchemeHandler.invalidateReads()
        watchdogLock.withLock {
            let task = $0
            $0 = nil
            return task
        }?.cancel()
    }

    /// Injects 06's leased reader. Production iOS composition stays with the integrator.
    /// Passing a reader does not relax PreviewKit's type, size, or containment checks.
    public func installAssetReader(_ reader: any PreviewAssetReading) {
        assetSchemeHandler.installReader(reader)
    }

    public func observe(_ session: DocumentSession, debounceNanoseconds: UInt64 = 150_000_000) async {
        var pendingTask: Task<Void, Never>?
        defer { pendingTask?.cancel() }
        for await change in session.textChanges() {
            pendingTask?.cancel()
            pendingTask = Task { [weak self] in
                if await (try? Task.sleep(nanoseconds: debounceNanoseconds)) != nil, !Task.isCancelled {
                    self?.render(change, for: session)
                }
            }
        }
    }

    /// Renders a session's text unless this exact presentation was the last one submitted.
    /// Showing the pane or switching documents renders at once, and the restarted
    /// `observe(_:)` yields the same text again ~150 ms later; that repeat would run the
    /// whole pipeline again under a new render ID and hold back pending navigation.
    public func render(_ change: DocumentTextChange, for session: DocumentSession? = nil) {
        if let session, lastSubmittedRender?.session === session,
           lastSubmittedRender?.key == renderSubmissionKey(change) { return }
        _ = submitRender(change, session: session)
    }

    @discardableResult func renderForTesting(_ change: DocumentTextChange) -> Int {
        submitRender(change)
    }

    func submitRender(_ change: DocumentTextChange, session: DocumentSession? = nil) -> Int {
        guard !isInvalidated else { return -1 }
        let ctx = cachedAssetContext(fileURL: change.fileURL)
        exportAssetAccess = nil
        return prepareRender(
            change, session: session, identity: nil, assetContext: ctx,
            assetRootID: assetSchemeHandler.updateAllowedRoot(ctx.allowedRoot)
        )
    }

    func prepareRender(
        _ change: DocumentTextChange, session: DocumentSession?, identity: IOSDocumentIdentity?,
        assetContext: PreviewAssetContext, assetRootID: String
    ) -> Int {
        guard !isInvalidated else { return -1 }
        beginRemoteImageRecovery(consumeDocumentAttempt: true)
        exportSourceText = change.text
        exportAssetRootURL = assetContext.allowedRoot
        failPendingExportWork(reason: "render-superseded")
        // Provenance names the newest submitted render, as before single-flight: a pending
        // render that a newer one replaces is never sent, so no DOM can carry its ID.
        checkboxSession = session
        checkboxVersion = change.version
        iosDocumentIdentity = identity
        return dispatchRender(change: change, baseDir: assetContext.baseDir, assetRootID: assetRootID)
    }

    func dispatchRender(change: DocumentTextChange, baseDir: String?, assetRootID: String) -> Int {
        guard !isInvalidated else { return -1 }
        let rid = nextRenderID
        nextRenderID += 1
        checkboxRenderID = rid
        lastSubmittedRender = checkboxSession.map {
            .init(session: $0, renderID: rid, key: renderSubmissionKey(change))
        }
        let docID = presentedDocumentIdentifier ?? change.fileURL?.standardizedFileURL.absoluteString
        scrollDeliveryState.registerRender(rid, documentIdentifier: docID)
        renderDispatch.pending = .init(change: change, renderID: rid, baseDir: baseDir, assetRootID: assetRootID)
        if recoversFromWebContentTermination, webContentProcessTerminated,
           consecutiveWebContentTerminations > Self.maximumConsecutiveRecoveries
        {
            consecutiveWebContentTerminations = Self.maximumConsecutiveRecoveries
            webContentProcessTerminated = false
            loadPreviewPage()
        }
        dispatchPendingRenderIfIdle()
        return rid
    }

    public func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        initialReadiness.finish()
        pageLoadGeneration = UUID()
        currentPageNavigation = nil
        isReady = false
        resetRenderDispatch(keepingPending: false)
        exportSourceText = ""
        exportAssetRootURL = nil
        exportAssetAccess =
            nil
        scrollDeliveryState.viewportInFlight = false
        scrollDeliveryState.viewportPending = nil
        scrollDeliveryState.viewportGeneration &+= 1
        scrollDeliveryState.failPendingDelivery()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "bridge")
        scriptMessageProxy.delegate = nil
        onPreviewScrolled = nil
        onLinkClicked = nil
        onCheckboxToggled = nil
        renderCompletionObserver = nil
        iosDocumentIdentity = nil
        eventHub.invalidate()
        assetSchemeHandler.invalidateReads()
        failPendingExportWork(reason: "invalidated")
        failPendingExportPDFPiece()
    }

    func shutdownForTesting() {
        invalidate()
    }

    var previewProvenanceForTesting: PreviewProvenance {
        .init(renderID: checkboxRenderID, version: checkboxVersion, identity: iosDocumentIdentity)
    }

    /// A missing block list is not stored, so this controller can compile again later.
    func applyCompiledRemoteImageRules(_ rules: PreviewRemoteImageRules) {
        guard !isInvalidated, liveRemoteImageRules == nil else { return }
        guard rules.blockAll != nil else {
            reportRemoteImageNetworkUnavailable()
            return
        }
        liveRemoteImageRules = rules
        allowRemoteImages = allowRemoteImages && rules.httpsImages != nil
        guard let rule = rules.rule(allowingHTTPSImages: allowRemoteImages) else {
            reportRemoteImageNetworkUnavailable()
            return
        }
        webView.configuration.userContentController.add(rule)
        activeContentRuleList = rule
        remoteImageNetworkUnavailable = false
        if isPageLoadActivated {
            loadPreviewPage()
            startInitialReadinessWatchdog()
        }
    }

    func reportRemoteImageNetworkUnavailable() {
        remoteImageNetworkUnavailable = true
        emitPreviewEvent(.contentRuleUnavailable)
        guard awaitsRemoteImageRules, liveRemoteImageRules == nil,
              !didScheduleInitialRemoteImageRecovery else { return }
        didScheduleInitialRemoteImageRecovery = true
        Task { @MainActor [weak self] in self?.beginRemoteImageRecovery(consumeDocumentAttempt: false) }
    }

    func loadPreviewPage(stoppingCurrentLoad: Bool = false) {
        // Fail closed: never parse the page while no content rule is installed.
        // The first controller compiles asynchronously, and a reload during that
        // wait must not open a window with the static `img-src https:` CSP alone.
        guard activeContentRuleList != nil, !remoteImageNetworkUnavailable else { return }
        isPageLoadActivated = true
        pageLoadGeneration = UUID()
        currentPageNavigation = nil
        if stoppingCurrentLoad { webView.stopLoading() }
        if let override = pageLoadOverrideForTesting {
            currentPageNavigation = override(webView, previewIndexURL)
        } else if let url = previewIndexURL {
            currentPageNavigation = webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            let html = "<!doctype html><meta charset=\"utf-8\"><main id=\"preview-root\"></main>"
                + "<script>window.PlainsongBridge={receive:function(){}}</script>"
            currentPageNavigation = webView.loadHTMLString(html, baseURL: nil)
        }
    }

    func sendPreviewSettings() {
        if isReady { send(.setTheme(SetThemePayload(theme: theme, allowRemoteImages: allowRemoteImages))) }
    }
}
