import AppKit
import MarkdownCore
import Network
import PDFKit
@testable import Plainsong
@testable import PreviewKit
import WebKit
import XCTest

@MainActor
final class ExportPDFOfflineTests: XCTestCase {
    func testIsolatedFileExportsMakeNoRequestsToTheLoopbackRecorder() async throws {
        let proxy = try ExportHTTPProxyClient()
        let image = "http://127.0.0.1:\(proxy.port)/worker-image.png"
        let rawImage = "http://127.0.0.1:\(proxy.port)/raw-worker-image.png"
        let fixture = try ExportHTMLCommandAppTests().makeFixture(text: """
        # Isolated PDF

        ![image](\(image))

        <img src="\(rawImage)" alt="raw image">
        """)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        fixture.appState.preferences.setAllowsRemoteImages(true)
        let destination = fixture.exportsDirectory.appendingPathComponent("offline-worker.pdf")
        let html = fixture.exportsDirectory.appendingPathComponent("offline-worker.html")
        let recorder = fixture.record(returning: [destination, html])
        let before = try await proxy.requests()
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsPDF()).value
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsHTML()).value
        let after = try await proxy.requests()
        XCTAssertEqual(after, before)
        // remark-rehype drops raw HTML. Only the Markdown image produces a placeholder.
        // RemoteImageNetworkPolicyTests injects actual image elements after parsing.
        XCTAssertEqual(recorder.results.count, 2)
        for result in recorder.results {
            guard case .exported(_, 1, _) = result.result else {
                return XCTFail("Expected one omitted network image, got \(recorder.results)")
            }
        }
        let markup = try String(contentsOf: html, encoding: .utf8)
        XCTAssertFalse(markup.contains(image))
        XCTAssertFalse(markup.contains(rawImage))
        _ = try await URLSession.shared.data(from: XCTUnwrap(URL(string: image)))
        let control = try await proxy.requests()
        XCTAssertEqual(control.last, "GET /worker-image.png")
    }

    func testPDFCaptureIssuesZeroHTTPRequestsWithLiveRemotePreferenceOn() async throws {
        let support = ExportHTMLCommandAppTests()
        let fixture = try support.makeFixture(text: """
        # PDF offline

        ![HTTP](http://plainsong-app-export.invalid/a.png)

        ![HTTPS](https://plainsong-app-export.invalid/b.png)

        $E=mc^2$
        """)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let proxy = try ExportHTTPProxyClient()
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: proxy.port))
        // The external recorder appends for the whole xcodebuild run (the HTML offline
        // test's positive control contributes CONNECTs), so only a baseline diff can
        // prove this test issued nothing.
        let baselineCount = try await proxy.requests().count
        func assertNoNewRequests() async throws {
            let requests = try await proxy.requests()
            XCTAssertEqual(requests.count, baselineCount)
        }
        try await assertNoNewRequests()
        let proxies = [ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))]
        fixture.appState.preferences.setAllowsRemoteImages(true)
        let destination = fixture.exportsDirectory.appendingPathComponent("offline.pdf")
        let proxyDataStore: @MainActor @Sendable () -> WKWebsiteDataStore = {
            let store = WKWebsiteDataStore.nonPersistent()
            store.proxyConfigurations = proxies
            return store
        }
        fixture.appState.exportHTMLOperations.websiteDataStoreProvider = proxyDataStore
        fixture.appState.exportHTMLOperations.inspectPDFControllerInProcess = true
        fixture.appState.exportHTMLOperations.destinationChooser = { _ in destination }
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsPDF()).value
        try await assertNoNewRequests()
        fixture.appState.exportHTMLOperations.destinationChooser = { _ in
            XCTFail("Print must not open a save panel")
            return nil
        }
        fixture.appState.exportHTMLOperations.printOperationRunner = { _, _ in true }
        try await XCTUnwrap(fixture.appState.printCurrentDocument()).value
        try await assertNoNewRequests()
        XCTAssertTrue(fixture.appState.preferences.allowsRemoteImages)
        let data = try Data(contentsOf: destination)
        XCTAssertTrue(data.starts(with: Data("%PDF".utf8)))
        let text = (0 ..< (PDFDocument(data: data)?.pageCount ?? 0)).compactMap {
            PDFDocument(data: data)?.page(at: $0)?.string
        }.joined()
        XCTAssertTrue(text.contains("PDF offline"))
        let live = PreviewController(
            previewIndexURL: PreviewController.defaultPreviewIndexURL(),
            websiteDataStore: proxyDataStore()
        )
        defer { live.invalidate() }
        live.setAllowsRemoteImages(true)
        _ = await live.renderForExport(DocumentTextChange(
            text: "![control](https://plainsong-app-export.invalid/control.png)", version: 1,
            fileKind: .markdown, fileURL: fixture.session.fileURL
        ))
        let deadline = Date().addingTimeInterval(10)
        var requests = try await proxy.requests()
        while requests.count == baselineCount, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
            requests = try await proxy.requests()
        }
        XCTAssertTrue(requests.contains { $0.contains("plainsong-app-export.invalid") })
    }
}
