import MarkdownCore
@testable import PreviewKit
import XCTest

@MainActor
final class ExportHTMLOmissionCountTests: XCTestCase {
    func testOmittedImageCountCountsOnlySerializerPlaceholderTags() {
        let tag = #"<span class="export-image-placeholder" role="img" aria-label="Image unavailable in export">"#
        func ready(_ html: String) -> PreviewHTMLExportResult {
            .ready(html: html, exportID: 1, renderID: 1)
        }

        XCTAssertEqual(ready("<p>none</p>").omittedImageCount, 0)
        XCTAssertEqual(ready("<p>\(tag)x</span></p>").omittedImageCount, 1)
        XCTAssertEqual(ready("\(tag)a</span>\(tag)b</span><p>\(tag)c</span></p>").omittedImageCount, 3)
        // Escaped text, a class without the role, and an attribute value are not placeholders.
        XCTAssertEqual(
            ready(#"<code>&lt;span class="export-image-placeholder" role="img"</code>"#).omittedImageCount,
            0
        )
        XCTAssertEqual(ready(#"<span class="export-image-placeholder">x</span>"#).omittedImageCount, 0)
        XCTAssertEqual(
            ready(#"<a title="&lt;span class=&quot;export-image-placeholder&quot; role=&quot;img&quot;">x</a>"#)
                .omittedImageCount,
            0
        )
        XCTAssertEqual(
            PreviewHTMLExportResult.failed(reason: "timeout", exportID: 1, renderID: 1).omittedImageCount,
            0
        )
    }

    /// WebKit delivers the HTML as an `NSString`: 8-bit storage for ASCII text, UTF-16 for the rest.
    /// The app counts on the main thread, so the time must stay near that of a plain byte search.
    func testCountingInALargeExportStaysCloseToAByteSearch() throws {
        let tag = #"<span class="export-image-placeholder" role="img""#
        let image = String(repeating: "QUJD", count: 5_000_000)
        for text in ["Text", "中文"] {
            let html = text + image + tag
            let delivered = try XCTUnwrap(NSMutableString(string: html).copy() as? String)
            let export = PreviewHTMLExportResult.ready(html: delivered, exportID: 1, renderID: 1)
            let bytes = Array(html.utf8), needle = Array(tag.utf8)
            let byteSearch = shortestTime { XCTAssertNotNil(memmem(bytes, bytes.count, needle, needle.count)) }
            let count = shortestTime { XCTAssertEqual(export.omittedImageCount, 1) }
            print("omitted image count, \(text): \(count), byte search \(byteSearch)")
            XCTAssertLessThan(count, byteSearch * 10, text)
        }
    }

    private func shortestTime(_ work: () -> Void) -> Duration {
        (0 ..< 3).map { _ in ContinuousClock().measure(work) }.min() ?? .zero
    }

    /// The real pipeline: an MDX author cannot forge a placeholder (the sanitizer drops `role`),
    /// while a missing image is counted exactly once.
    func testAuthoredLookalikeIsNotCountedButAMissingImageIs() async throws {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("plainsong-omission-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let controller = try PreviewController(previewIndexURL: PreviewBundleFixture.indexURL())
        defer { controller.invalidate() }
        addTeardownBlock { @MainActor [controller] in controller.invalidate() }
        controller.exportTimeoutNanoseconds = 30_000_000_000
        controller.setAllowsRemoteImages(false)

        let render = await controller.renderForExport(DocumentTextChange(
            text: """
            # Lookalike

            <span className="export-image-placeholder" role="img" aria-label="forged">forged</span>

            ![missing](missing.png)
            """,
            version: 1,
            fileKind: .mdx,
            fileURL: directory.appendingPathComponent("post.mdx")
        ))
        guard case let .completed(renderID) = render else {
            return XCTFail("Expected a completed render, got \(render)")
        }
        let result = await controller.exportHTML(matchingRenderID: renderID)
        guard case let .ready(html, _, _) = result else {
            return XCTFail("Expected ready HTML, got \(result)")
        }
        XCTAssertTrue(html.contains("forged"))
        XCTAssertEqual(result.omittedImageCount, 1)
    }
}
