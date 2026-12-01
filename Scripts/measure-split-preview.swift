import AppKit
import WebKit

@MainActor
private final class SplitPreviewProbe: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private let events: AsyncStream<[String: Any]>
    private let sender: AsyncStream<[String: Any]>.Continuation

    override init() {
        (events, sender) = AsyncStream.makeStream()
    }

    func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
        if let event = message.body as? [String: Any] { sender.yield(event) }
    }

    func webView(_: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: Error) {
        sender.yield(["navigationError": error])
    }

    func webView(_: WKWebView, didFail _: WKNavigation!, withError error: Error) {
        sender.yield(["navigationError": error])
    }

    func run(page: URL, fixture: String) async throws {
        let text = try String(contentsOfFile: "Fixtures/" + fixture, encoding: .utf8)
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "bridge")
        defer { config.userContentController.removeScriptMessageHandler(forName: "bridge") }
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 750), configuration: config)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -3000, y: -3000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        var messages = events.makeAsyncIterator()
        guard FileManager.default.isReadableFile(atPath: page.path) else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: page.path])
        }
        view.navigationDelegate = self
        view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        while let event = await messages.next() {
            if let error = event["navigationError"] as? Error { throw error }
            if event["name"] as? String == "ready" { break }
        }

        let middle = text.index(text.startIndex, offsetBy: text.count / 2)
        let paragraph = fixture == "meeting-notes.md" ? text.range(of: "The editor should feel") :
            text.range(of: "This deterministic paragraph", range: middle ..< text.endIndex)
        guard let paragraph, let boundary = text.range(of: "\n\n", range: paragraph.upperBound ..< text.endIndex) else {
            fatalError("Missing target paragraph in \(fixture)")
        }
        let left = String(text[..<boundary.lowerBound])
        let right = String(text[boundary.lowerBound...])
        var source = text
        for version in 0 ... 7 {
            let marker = "AuditSample\(version)"
            let mode: String
            switch version {
            case 0:
                mode = "prime"
            case 1:
                source = left + " " + marker + right
                mode = "warm"
            case 2 ... 4:
                source = source.replacingOccurrences(of: "AuditSample\(version - 1)", with: marker)
                mode = "inline"
            default:
                let additions = (5 ... version).map { "\n\nAuditSample\($0)" }.joined()
                source = left + " AuditSample4" + additions + right
                mode = "paragraph"
            }
            let payload: [String: Any] = [
                "renderID": version, "version": version, "fileKind": "md", "text": source,
                "baseDir": NSNull(), "assetRootID": "", "theme": "light", "allowRemoteImages": false,
            ]
            let start = ProcessInfo.processInfo.systemUptime
            _ = try await view.callAsyncJavaScript(
                "window.PlainsongBridge.receive({name:'render',payload})",
                arguments: ["payload": payload], in: nil, contentWorld: .page
            )
            while let event = await messages.next() {
                if event["name"] as? String == "renderComplete",
                   (event["payload"] as? [String: Any])?["renderID"] as? Int == version { break }
            }
            let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
            let valid = try await view.callAsyncJavaScript(
                """
                await document.fonts.ready
                document.body.getBoundingClientRect()
                const root = document.getElementById('preview-root')
                return root.childElementCount > 0 && (!check || root.textContent.includes(marker))
                """, arguments: ["check": version > 0, "marker": marker], in: nil, contentWorld: .page
            )
            precondition(valid as? Bool == true)
            print(String(format: "%@ %@ %d %.2f ms", fixture, mode, version, elapsed))
            let scroll = try await view.callAsyncJavaScript(
                """
                function step() {
                  const original = window.requestAnimationFrame
                  let action
                  window.requestAnimationFrame = handler => { action = handler; return 42 }
                  try { window.dispatchEvent(new Event('scroll')) } finally { window.requestAnimationFrame = original }
                  if (!action) return -1
                  const start = performance.now()
                  action(start)
                  return performance.now() - start
                }
                return [step(),step(),document.querySelectorAll('#preview-root [data-line]').length]
                """, arguments: [:], in: nil, contentWorld: .page
            )
            print("\(fixture) scroll first/warm/anchors \(scroll ?? "none")")
        }
    }
}

let application = NSApplication.shared
let page = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "App/Resources/preview/index.html")
    .standardizedFileURL
Task { @MainActor in
    do {
        for fixture in ["meeting-notes.md", "perf-100kb.md", "large-1mb.md"] {
            try await SplitPreviewProbe().run(page: page, fixture: fixture)
        }
        exit(0)
    } catch {
        print(error)
        exit(1)
    }
}

Timer.scheduledTimer(withTimeInterval: 120, repeats: false) { _ in
    print("Timed out waiting for the preview")
    exit(2)
}

application.run()
