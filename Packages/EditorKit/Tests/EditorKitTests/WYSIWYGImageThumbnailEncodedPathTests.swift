import AppKit
@testable import EditorKit
import MarkdownCore
import XCTest

@MainActor
extension WYSIWYGImageThumbnailPresentationTests {
    func testInsertedLineFeedAndBackslashNamesHaveAnImageRegion() throws {
        for (path, destination) in [
            ("assets/a\nb.png", "assets/a%0Ab.png"),
            ("assets/a%0Ab.png", "assets/a%250Ab.png"),
            ("assets/a\\b.png", "assets/a%5Cb.png"),
        ] {
            let insertion = SmartPaste.imageInsertion(relativePath: path)
            let storage = insertion as NSString
            let highlighted = MarkdownSyntaxHighlighter().highlight(
                insertion,
                fileKind: .markdown,
                visibleRange: NSRange(location: 0, length: storage.length),
                developmentPresentation: .inlineFoldReveal,
                selection: NSRange(location: storage.length, length: 0)
            )
            let regions = try XCTUnwrap(highlighted.foldPlan).imageRegions
            XCTAssertEqual(regions.map { storage.substring(with: $0.sourcePathRange) }, [destination])
        }
    }

    /// The loader reads `a%20b.png` as `a b.png` or, when that is missing, as written. A change
    /// to either file can change the picture; a change to another file cannot.
    func testRefreshOfEitherFileAnEncodedSourceCanNameReloadsIt() async throws {
        let refreshProxy = EditorImageThumbnailRefreshProxy()
        let source = "Top\n![a](a%20b.png)\nBottom\n"
        let range = (source as NSString).range(of: "![a](a%20b.png)")
        let fixture = try makeWindowedEditor(
            source: source,
            outcomes: ["a%20b.png": .failed(.missingFile)],
            refreshProxy: refreshProxy
        )
        _ = try await waitForMarker(in: fixture.textView, range: range) { $0.visualState == .failed }

        for (index, path) in ["posts/a b.png", "posts/a%20b.png"].enumerated() {
            let date = Date(timeIntervalSinceReferenceDate: Double(index + 1))
            await fixture.loader.setOutcome(
                Self.readyOutcome(source: "a%20b.png", resolvedPath: path, modificationDate: date),
                for: "a%20b.png"
            )
            refreshProxy.invalidateThumbnails(forWorkspaceRelativePaths: ["posts/other.png"])
            refreshProxy.invalidateThumbnails(forWorkspaceRelativePaths: [path])
            let marker = try await waitForMarker(in: fixture.textView, range: range) { marker in
                if case let .ready(_, readyDate, _, _, _) = marker.visualState { return readyDate == date }
                return false
            }
            XCTAssertEqual(marker.resolvedWorkspaceRelativePath, path)
        }
        let requests = await fixture.loader.recordedRequests()
        XCTAssertEqual(requests.map(\.source), Array(repeating: "a%20b.png", count: 3))
    }
}
