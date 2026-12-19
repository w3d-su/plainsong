import MarkdownCore
@testable import PreviewKit
import XCTest

@MainActor
final class ExportHTMLOmissionCountTests: XCTestCase {
    func testPreparationLeavesTheMainThreadForBothProducts() async {
        let result = PreviewHTMLExportResult.ready(
            html: PreviewHTMLExportResult.omittedImagePlaceholderTag, exportID: 1, renderID: 2
        )
        for includeHTML in [true, false] {
            let started = expectation(description: "Preparing export with includeHTML=\(includeHTML)")
            let prepared = await result.prepareFileExport(includeHTML: includeHTML) {
                XCTAssertFalse(Thread.isMainThread)
                started.fulfill()
            }
            await fulfillment(of: [started], timeout: 1)
            XCTAssertEqual(prepared.omittedImageCount, 1)
            XCTAssertEqual(prepared.html != nil, includeHTML)
        }
    }

    func testPreparingFilesCountsTheExactUTF8WrittenAndOmitsTheHTMLForPDF() async throws {
        let marker = PreviewHTMLExportResult.omittedImagePlaceholderTag
        let source = String(repeating: "📝 文字 e\u{301} \(marker)\(marker)", count: 4096) + marker.dropLast()
        let units = Array(source.utf16)
        let bridged = NSString(characters: units, length: units.count) as String
        for html in [source, bridged] {
            let result = PreviewHTMLExportResult.ready(html: html, exportID: 1, renderID: 2)
            let file = await result.prepareFileExport(includeHTML: true)
            XCTAssertEqual(try XCTUnwrap(file.html), Data(source.utf8))
            XCTAssertEqual(file.omittedImageCount, 8192)
            XCTAssertEqual(result.omittedImageCount, file.omittedImageCount)
            let pdf = await result.prepareFileExport(includeHTML: false)
            XCTAssertNil(pdf.html)
            XCTAssertEqual(pdf.omittedImageCount, file.omittedImageCount)
        }
        let failure = PreviewHTMLExportResult.failed(reason: "timeout", exportID: 1, renderID: 2)
        let missing = await failure.prepareFileExport(includeHTML: true)
        XCTAssertNil(missing.html)
        XCTAssertEqual(missing.omittedImageCount, 0)
    }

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
