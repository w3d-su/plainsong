import CoreFoundation
import Foundation
import MarkdownCore
@preconcurrency import WebKit
#if os(macOS)
    import AppKit
#else
    import UIKit
#endif

extension ExportHTMLResultPayload {
    /// Mirrors the Codable schema, without copying a large HTML string through JSON.
    init?(bridgeBody: Any?) {
        let nonNeg: (Any?) -> Int? = {
            guard let num = $0 as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(),
                  let int = Int(exactly: num.doubleValue), int >= 0 else { return nil }
            return int
        }
        guard let dict = bridgeBody as? [String: Any], let eid = nonNeg(dict["exportID"]),
              let rid = nonNeg(dict["renderID"]), let st = dict["state"] as? [String: Any] else { return nil }
        let parsed: ExportHTMLResultState? = switch st["kind"] as? String {
        case "ready": (st["html"] as? String).map { .ready(html: $0) }
        case "failed": (st["reason"] as? String).map { .failed(reason: $0) }
        case "resourcesNeeded": (st["resources"] as? [[String: Any]]).flatMap { entries in
                let list = entries.compactMap { entry -> ExportResourceDescriptor? in
                    guard let id = entry["resourceID"] as? String, let raw = entry["kind"] as? String,
                          let kind = ExportResourceKind(rawValue: raw),
                          let src = entry["src"] as? String else { return nil }
                    return .init(resourceID: id, kind: kind, src: src)
                }
                return list.count == entries.count ? .resourcesNeeded(resources: list) : nil
            }
        default: nil
        }
        guard let parsed else { return nil }
        self.init(exportID: eid, renderID: rid, state: parsed)
    }
}

final class ScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(controller, didReceive: message)
    }
}

extension PreviewController: WKScriptMessageHandler, WKNavigationDelegate {
    public func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "bridge", Self.acceptsBridgeSender(
            isMainFrame: message.frameInfo.isMainFrame, sender: message.webView, owner: webView
        ) else { return }
        receiveBridgeBody(message.body)
    }

    /// Defense in depth: the bridge belongs to this controller's page. The CSP already
    /// keeps frames out, so a message from a subframe or another web view is not ours.
    nonisolated static func acceptsBridgeSender(isMainFrame: Bool, sender: AnyObject?, owner: AnyObject) -> Bool {
        isMainFrame && sender === owner
    }

    /// Reads typed fields straight from WebKit's Foundation body. Export HTML can be many
    /// MiB and the others arrive per scroll frame, so none of them round-trips through
    /// `JSONSerialization` and a fresh `JSONDecoder` on the main actor.
    func receiveBridgeBody(_ body: Any) {
        guard !isInvalidated else { return }
        if let env = body as? [String: Any], env["name"] as? String == "exportHTMLResult" {
            if let payload = ExportHTMLResultPayload(bridgeBody: env["payload"]) { handleExportHTMLResult(payload) }
            return
        }
        if let msg = BridgeMessage(inboundBridgeBody: body) { receive(msg) }
    }

    /// Unified Swift->JS bridge transport via `callAsyncJavaScript` (no JSON string interpolation).
    func send(_ message: BridgeMessage, completion: (@MainActor (Bool) -> Void)? = nil) {
        if let override = bridgeTransportOverrideForTesting {
            override(message, completion)
            return
        }
        guard let body = message.outboundBridgeBody else {
            completion?(false)
            return
        }
        webView.callAsyncJavaScript(
            "window.PlainsongBridge.receive(message);", arguments: ["message": body], in: nil, in: .page
        ) { if case .failure = $0 { completion?(false) } else { completion?(true) } }
    }

    /// `BridgeMessage.render(payload)` as Foundation objects. A nil `baseDir` is omitted,
    /// as `JSONEncoder` omits it; Booleans stay `CFBoolean` so JavaScript sees `true`/`false`.
    nonisolated static func renderMessageBody(_ payload: RenderPayload) -> [String: Any] {
        BridgeMessage.renderBody(payload)
    }

    /// `BridgeMessage.exportHTML(payload)` as Foundation objects. Nil fields are omitted,
    /// as `JSONEncoder` omits them.
    nonisolated static func exportHTMLMessageBody(_ payload: ExportHTMLPayload) -> [String: Any] {
        BridgeMessage.exportHTMLBody(payload)
    }

    func receive(_ message: BridgeMessage) {
        switch message {
        case let .ready(payload):
            guard payload.protocolVersion == PreviewBridge.protocolVersion else { return }
            if initialReadiness.requiresRetryProbe {
                if currentPageNavigation == nil { probePageReadiness() }
                return
            }
            markReadyAndFlushPendingRender()
        case let .renderComplete(payload): handleRenderCompleteMessage(payload)
        case let .previewScrolled(payload): onPreviewScrolled?(payload.topVisibleLine)
        case let .linkClicked(payload): openOrReportLink(payload.href)
        case let .checkboxToggled(payload): handleCheckboxToggledMessage(payload)
        case let .exportHTMLResult(payload): handleExportHTMLResult(payload)
        case .render, .scrollToLine, .setTheme, .exportHTML: break
        }
    }

    private func handleRenderCompleteMessage(_ payload: RenderCompletePayload) {
        if let obs = renderTimingObserver, let sent = renderDispatch.sentUptimes.removeValue(forKey: payload.renderID) {
            obs(.init(
                renderID: payload.renderID, version: payload.version,
                sentUptime: sent, completedUptime: ProcessInfo.processInfo.systemUptime
            ))
        }
        if scrollDeliveryState.recordRenderCompletion(payload.renderID) {
            renderCompletionObserver?(payload)
            if let id = iosDocumentIdentity {
                emitPreviewEvent(.renderCompleted(documentID: id, renderID: payload.renderID, version: payload.version))
            }
            if let pending = pendingExportRender, pending.renderID == payload.renderID {
                pendingExportRender = nil
                pending.waiter.resolve(.completed(renderID: payload.renderID))
            }
            flushPendingScrollDeliveryIfReady()
            consecutiveWebContentTerminations = 0
        }
        // A superseded render still frees the slot the newer pending render waits on.
        renderDidSettle(payload.renderID)
    }

    private func handleCheckboxToggledMessage(_ payload: CheckboxToggledPayload) {
        guard payload.renderID == checkboxRenderID, payload.version == checkboxVersion else { return }
        if let session = checkboxSession { onCheckboxToggled?(payload.line, payload.checked, payload.version, session) }
        if let id = iosDocumentIdentity {
            emitPreviewEvent(.checkboxRequested(
                revision: .init(documentID: id, version: payload.version),
                renderID: payload.renderID, line: payload.line, checked: payload.checked
            ))
        }
    }

    public func webViewWebContentProcessDidTerminate(_: WKWebView) {
        initialReadiness.finish()
        initialReadiness.requiresRetryProbe = false
        pageLoadGeneration = UUID()
        currentPageNavigation = nil
        isReady = false
        webContentProcessTerminated = true
        let newest = renderDispatch.pending ?? renderDispatch.lastSent
        // The in-flight render and any queued viewport scroll died with the process.
        resetRenderDispatch(keepingPending: !recoversFromWebContentTermination)
        failPendingExportWork(reason: "web-content-process-terminated")
        failPendingExportPDFPiece()
        scrollDeliveryState.failPendingDelivery()
        let nextGen = scrollDeliveryState.viewportGeneration &+ 1
        scrollDeliveryState = PreviewScrollDeliveryState(viewportGeneration: nextGen)
        recoverFromWebContentTermination(resubmitting: newest)
    }

    public func webView(
        _: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let policy = Self.navigationPolicy(for: navigationAction.request.url, previewIndexURL: previewIndexURL)
        onNavigationDecisionForTesting?(navigationAction.request.url, policy)
        decisionHandler(policy)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, !isReady || initialReadiness.requiresRetryProbe else { return } // BUG-11
        guard !retriesSilentInitialLoad || currentPageNavigation == nil || navigation === currentPageNavigation
        else { return }
        probePageReadiness()
    }

    func probePageReadiness() {
        guard !isInvalidated, !webContentProcessTerminated else { return }
        let gen = pageLoadGeneration
        let accept: @MainActor (Any?) -> Void = { [weak self] in self?.receiveReadinessProbe($0, generation: gen) }
        if let override = readinessProbeOverrideForTesting { override(accept) } else {
            webView.evaluateJavaScript(
                "window.PlainsongPreview && window.PlainsongPreview.PROTOCOL_VERSION",
                completionHandler: { @MainActor result, _ in accept(result) }
            )
        }
    }

    /// The asynchronous probe belongs to the page that issued it, not a later reload.
    func receiveReadinessProbe(_ result: Any?, generation: UUID) {
        let ver = (result as? NSNumber)?.intValue ?? (result as? Int)
        guard generation == pageLoadGeneration, ver == PreviewBridge.protocolVersion else { return }
        initialReadiness.requiresRetryProbe = false
        markReadyAndFlushPendingRender()
    }

    private func markReadyAndFlushPendingRender() {
        guard !isInvalidated else { return }
        initialReadiness.finish()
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
        guard scheme == "http" || scheme == "https" else { return }
        emitPreviewEvent(.externalLinkRequested(url))
        if let opener = externalURLOpenerOverrideForTesting { opener(url) } else {
            #if os(macOS)
                NSWorkspace.shared.open(url)
            #else
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            #endif
        }
    }

    nonisolated static func defaultPreviewIndexURL() -> URL? {
        Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "preview")?.standardizedFileURL
    }

    nonisolated static func navigationPolicy(for url: URL?, previewIndexURL: URL?) -> WKNavigationActionPolicy {
        guard let url = url?.standardizedFileURL, let idx = previewIndexURL?.standardizedFileURL,
              url.isFileURL, url == idx else { return .cancel }
        return .allow
    }
}

public extension PreviewController {
    func setTheme(_ theme: String) {
        guard theme != self.theme else { return }
        self.theme = theme
        if isReady { lastSubmittedRender?.key.theme = theme } // BUG-14
        #if os(macOS)
            if webView.responds(to: NSSelectorFromString("_setDrawsBackground:")) {
                webView.setValue(!PreviewPlatform.transparentPageThemes.contains(theme), forKey: "drawsBackground")
            }
        #endif
        sendPreviewSettings()
    }

    func setAllowsRemoteImages(_ allowRemoteImages: Bool) {
        guard !locksRemoteImagesOff else { return }
        if awaitsRemoteImageRules, liveRemoteImageRules == nil {
            self.allowRemoteImages = allowRemoteImages
            return
        }
        let enforced = enforcedRemoteImageAllowance(allowRemoteImages)
        guard enforced != self.allowRemoteImages else { return }
        self.allowRemoteImages = enforced
        if isReady { lastSubmittedRender?.key.allowRemoteImages = enforced }
        sendPreviewSettings()
    }

    /// Applies from the next render. Unlike the theme, the setting changes the rendered HTML,
    /// so the owner renders the shown document again after a change, and an export controller
    /// sets it before its only render.
    func setLineBreaks(_ lineBreaks: PreviewLineBreaks) {
        self.lineBreaks = lineBreaks
    }

    func setWorkspaceAssetRoot(_ rootURL: URL?) {
        workspaceAssetRootURL = rootURL?.standardizedFileURL
    }
}
