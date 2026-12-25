import CoreFoundation
import Foundation
import MarkdownCore
@preconcurrency import WebKit

extension ExportHTMLResultPayload {
    init?(bridgeBody: Any?) {
        guard let dict = bridgeBody as? [String: Any],
              let exportID = Self.nonNegativeInt(dict["exportID"]),
              let renderID = Self.nonNegativeInt(dict["renderID"]),
              let state = dict["state"] as? [String: Any],
              let parsed = Self.parseState(state)
        else { return nil }
        self.init(exportID: exportID, renderID: renderID, state: parsed)
    }

    private static func nonNegativeInt(_ value: Any?) -> Int? {
        guard let num = value as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(),
              let int = Int(exactly: num.doubleValue), int >= 0 else { return nil }
        return int
    }

    private static func parseState(_ state: [String: Any]) -> ExportHTMLResultState? {
        switch state["kind"] as? String {
        case "ready":
            return (state["html"] as? String).map { .ready(html: $0) }
        case "failed":
            return (state["reason"] as? String).map { .failed(reason: $0) }
        case "resourcesNeeded":
            guard let entries = state["resources"] as? [[String: Any]] else { return nil }
            var resources: [ExportResourceDescriptor] = []
            resources.reserveCapacity(entries.count)
            for entry in entries {
                guard let id = entry["resourceID"] as? String,
                      let rawKind = entry["kind"] as? String,
                      let resKind = ExportResourceKind(rawValue: rawKind),
                      let src = entry["src"] as? String
                else { return nil }
                resources.append(ExportResourceDescriptor(resourceID: id, kind: resKind, src: src))
            }
            return .resourcesNeeded(resources: resources)
        default:
            return nil
        }
    }
}

final class ScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(controller, didReceive: message)
    }
}

extension PreviewController: WKScriptMessageHandler {
    public func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        let accepted = Self.acceptsBridgeSender(
            isMainFrame: message.frameInfo.isMainFrame, sender: message.webView, owner: webView
        )
        guard message.name == "bridge", accepted else { return }
        receiveBridgeBody(message.body)
    }

    nonisolated static func acceptsBridgeSender(isMainFrame: Bool, sender: AnyObject?, owner: AnyObject) -> Bool {
        isMainFrame && sender === owner
    }

    func receiveBridgeBody(_ body: Any) {
        guard !isInvalidated else { return }
        if let envelope = body as? [String: Any], envelope["name"] as? String == "exportHTMLResult" {
            if let payload = ExportHTMLResultPayload(bridgeBody: envelope["payload"]) {
                handleExportHTMLResult(payload)
            }
            return
        }
        guard let bridgeMessage = BridgeMessage(inboundBridgeBody: body) else { return }
        receive(bridgeMessage)
    }

    /// Unified Swift->JS bridge transport via `callAsyncJavaScript` (no JSON string interpolation).
    func send(_ message: BridgeMessage, completion: (@MainActor (Bool) -> Void)? = nil) {
        if let bridgeTransportOverrideForTesting {
            bridgeTransportOverrideForTesting(message, completion)
            return
        }
        guard let body = message.outboundBridgeBody else { completion?(false); return }
        webView.callAsyncJavaScript(
            "window.PlainsongBridge.receive(message);",
            arguments: ["message": body],
            in: nil,
            in: .page
        ) { result in
            if case .failure = result { completion?(false) } else { completion?(true) }
        }
    }

    nonisolated static func renderMessageBody(_ payload: RenderPayload) -> [String: Any] {
        BridgeMessage.renderBody(payload)
    }

    nonisolated static func exportHTMLMessageBody(_ payload: ExportHTMLPayload) -> [String: Any] {
        BridgeMessage.exportHTMLBody(payload)
    }
}

extension PreviewController: WKNavigationDelegate {
    func receive(_ message: BridgeMessage) {
        switch message {
        case let .ready(payload): handleReadyMessage(payload)
        case let .renderComplete(payload): handleRenderCompleteMessage(payload)
        case let .previewScrolled(payload): onPreviewScrolled?(payload.topVisibleLine)
        case let .linkClicked(payload): openOrReportLink(payload.href)
        case let .checkboxToggled(payload): handleCheckboxToggledMessage(payload)
        case let .exportHTMLResult(payload): handleExportHTMLResult(payload)
        case .render, .scrollToLine, .setTheme, .exportHTML: break
        }
    }

    private func handleReadyMessage(_ payload: ReadyPayload) {
        guard payload.protocolVersion == PreviewBridge.protocolVersion else { return }
        if initialReadiness.requiresRetryProbe {
            if currentPageNavigation == nil { probePageReadiness() }
            return
        }
        markReadyAndFlushPendingRender()
    }

    private func handleRenderCompleteMessage(_ payload: RenderCompletePayload) {
        reportRenderTiming(payload)
        if scrollDeliveryState.recordRenderCompletion(payload.renderID) {
            renderCompletionObserver?(payload)
            if let id = iosDocumentIdentity {
                emitPreviewEvent(.renderCompleted(
                    documentID: id, renderID: payload.renderID, version: payload.version
                ))
            }
            completePendingExportRender(payload.renderID)
            flushPendingScrollDeliveryIfReady()
            noteRenderCompletedForRecovery()
        }
        renderDidSettle(payload.renderID)
    }

    private func handleCheckboxToggledMessage(_ payload: CheckboxToggledPayload) {
        guard payload.renderID == checkboxRenderID, payload.version == checkboxVersion else { return }
        if let session = checkboxSession {
            onCheckboxToggled?(payload.line, payload.checked, payload.version, session)
        }
        if let id = iosDocumentIdentity {
            emitPreviewEvent(.checkboxRequested(
                revision: IOSDocumentRevision(documentID: id, version: payload.version),
                renderID: payload.renderID, line: payload.line, checked: payload.checked
            ))
        }
    }

    public func webViewWebContentProcessDidTerminate(_: WKWebView) {
        finishInitialReadinessWatchdog()
        initialReadiness.requiresRetryProbe = false
        invalidatePageReadiness()
        isReady = false
        webContentProcessTerminated = true
        let newestRender = renderDispatch.pending ?? renderDispatch.lastSent
        resetRenderDispatch(keepingPending: !recoversFromWebContentTermination)
        viewportScrollQueue.reset()
        failPendingExportWork(reason: "web-content-process-terminated")
        failPendingExportPDFPiece()
        scrollDeliveryState.failPendingDelivery()
        scrollDeliveryState = PreviewScrollDeliveryState()
        recoverFromWebContentTermination(resubmitting: newestRender)
    }

    public func webView(
        _: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let policy = Self.navigationPolicy(for: navigationAction.request.url, previewIndexURL: previewIndexURL)
        onNavigationDecisionForTesting?(navigationAction.request.url, policy)
        decisionHandler(policy)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        // BUG-11 fix: skip redundant startup probe & double setTheme when `.ready` already succeeded.
        guard !isReady || initialReadiness.requiresRetryProbe else { return }
        guard !retriesSilentInitialLoad || currentPageNavigation == nil || navigation === currentPageNavigation else {
            return
        }
        probePageReadiness()
    }

    func probePageReadiness() {
        guard !isInvalidated, !webContentProcessTerminated else { return }
        let gen = pageLoadGeneration
        let accept: @MainActor (Any?) -> Void = { [weak self] result in
            self?.receiveReadinessProbe(result, generation: gen)
        }
        if let override = readinessProbeOverrideForTesting { override(accept) } else {
            webView.evaluateJavaScript(
                "window.PlainsongPreview && window.PlainsongPreview.PROTOCOL_VERSION",
                completionHandler: { @MainActor result, _ in accept(result) }
            )
        }
    }

    func receiveReadinessProbe(_ result: Any?, generation: UUID) {
        let version = (result as? NSNumber)?.intValue ?? (result as? Int)
        guard generation == pageLoadGeneration, version == PreviewBridge.protocolVersion else { return }
        initialReadiness.requiresRetryProbe = false
        markReadyAndFlushPendingRender()
    }

    private func markReadyAndFlushPendingRender() {
        guard !isInvalidated else { return }
        finishInitialReadinessWatchdog()
        let becameReady = !isReady
        isReady = true
        if becameReady { emitPreviewEvent(.ready) }
        if renderDispatch.pending != nil { dispatchPendingRenderIfIdle() } else { sendPreviewSettings() }
    }

    private func openOrReportLink(_ href: String) {
        guard let url = URL(string: href), let scheme = url.scheme?.lowercased() else {
            onLinkClicked?(href)
            if let id = iosDocumentIdentity { emitPreviewEvent(.relativeLinkRequested(documentID: id, href: href)) }
            return
        }
        if scheme == "http" || scheme == "https" {
            emitPreviewEvent(.externalLinkRequested(url))
            if let opener = externalURLOpenerOverrideForTesting { opener(url) } else {
                PreviewPlatform.openExternalURL(url)
            }
        }
    }

    nonisolated static func defaultPreviewIndexURL() -> URL? {
        Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "preview")?.standardizedFileURL
    }

    nonisolated static func navigationPolicy(for url: URL?, previewIndexURL: URL?) -> WKNavigationActionPolicy {
        guard let url = url?.standardizedFileURL, let index = previewIndexURL?.standardizedFileURL,
              url.isFileURL, url == index else { return .cancel }
        return .allow
    }
}

public extension PreviewController {
    func setTheme(_ theme: String) {
        guard theme != self.theme else { return }
        setThemeFlag(theme)
        // BUG-14: keep duplicate-suppression key synced with settings sent to JS.
        if isReady { lastSubmittedRender?.key.theme = theme }
        PreviewPlatform.setDrawsBaseBackground(!PreviewPlatform.transparentPageThemes.contains(theme), in: webView)
        sendPreviewSettings()
    }

    func setAllowsRemoteImages(_ allowRemoteImages: Bool) {
        guard !locksRemoteImagesOff else { return }
        if awaitsRemoteImageRules, liveRemoteImageRules == nil {
            setAllowRemoteImagesFlag(allowRemoteImages)
            return
        }
        let enforced = enforcedRemoteImageAllowance(allowRemoteImages)
        guard enforced != self.allowRemoteImages else { return }
        setAllowRemoteImagesFlag(enforced)
        if isReady { lastSubmittedRender?.key.allowRemoteImages = enforced }
        sendPreviewSettings()
    }

    func setLineBreaks(_ lineBreaks: PreviewLineBreaks) {
        setLineBreaksFlag(lineBreaks)
    }

    func setWorkspaceAssetRoot(_ rootURL: URL?) {
        setWorkspaceAssetRootFlag(rootURL?.standardizedFileURL)
    }
}
