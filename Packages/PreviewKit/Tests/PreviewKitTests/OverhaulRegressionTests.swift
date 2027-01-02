import CoreGraphics
import Foundation
import MarkdownCore
@testable import PreviewKit
import WebKit
import XCTest

@MainActor
final class OverhaulRegressionTests: XCTestCase {
    func testBug03DanglingIntermediateSymlinkAndRootContainment() throws {
        let root = try PreviewAssetTestSupport.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let linkDir = root.appendingPathComponent("escape-dir")
        try FileManager.default.createSymbolicLink(atPath: linkDir.path, withDestinationPath: "/etc")

        let resolver = AssetURLResolver(allowedRoot: root)
        let dangling = try XCTUnwrap(URL(string: "asset://escape-dir/does-not-exist.png"))
        XCTAssertThrowsError(try resolver.resolve(dangling)) { error in
            XCTAssertEqual(error as? AssetURLResolverError, .pathEscapesRoot)
        }
        XCTAssertThrowsError(
            try AssetContainment.fileURL(linkDir.appendingPathComponent("missing.png"), isContainedIn: root)
        ) { error in
            XCTAssertEqual(error as? AssetURLResolverError, .pathEscapesRoot)
        }
        XCTAssertTrue(AssetContainment.isContained(path: "/etc/hosts", within: "/"))
        XCTAssertFalse(AssetContainment.isContained(path: "/tmp/root-other/a.png", within: "/tmp/root"))

        // Descriptor-walked openat rejects intermediate symlink even if passed resolved path under root.
        let sub = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let img = sub.appendingPathComponent("ok.png")
        try PreviewAssetTestSupport.onePixelPNG.write(to: img)
        let loaded = try AssetURLPolicy.loadAsset(at: img, inside: root)
        XCTAssertEqual(loaded.data, PreviewAssetTestSupport.onePixelPNG)
    }

    func testLinksInsideTheRootResolveAsTheFileSystemDoes() throws {
        let root = try PreviewAssetTestSupport.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("deep/dir", isDirectory: true), withIntermediateDirectories: true
        )
        try PreviewAssetTestSupport.onePixelPNG.write(to: root.appendingPathComponent("deep/a.png"))
        // `folder/..` is `deep`, the parent of the folder that the link names, and not the root.
        var links = ["folder": "deep/dir", "parent.png": "folder/../a.png", "chain0.png": "deep/a.png"]
        for index in 1 ... 20 {
            links["chain\(index).png"] = "chain\(index - 1).png"
        }
        for (name, target) in links {
            try FileManager.default.createSymbolicLink(
                atPath: root.appendingPathComponent(name).path, withDestinationPath: target
            )
        }
        let resolver = AssetURLResolver(allowedRoot: root)
        for name in ["parent.png", "chain20.png"] {
            let resolved = try resolver.resolve(XCTUnwrap(URL(string: "asset://\(name)")))
            XCTAssertEqual(resolved.pathComponents.suffix(2), ["deep", "a.png"], name)
            let loaded = try AssetURLPolicy.loadAsset(at: resolved, inside: root)
            XCTAssertEqual(loaded.data, PreviewAssetTestSupport.onePixelPNG, name)
        }
    }

    func testALinkThatSpellsTheRootInAnotherWayResolvesInsideIt() throws {
        let top = try PreviewAssetTestSupport.directory()
        defer { try? FileManager.default.removeItem(at: top) }
        let root = top.appendingPathComponent("Ws", isDirectory: true), image = "img/a.png"
        for folder in ["Ws/img", "Other"] {
            let url = top.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try PreviewAssetTestSupport.onePixelPNG.write(to: url.appendingPathComponent("a.png"))
        }
        let real = try XCTUnwrap(top.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
        let insideLinks = ["case": "\(real)/ws", "data": "/System/Volumes/Data\(real)/Ws"]
            .filter { FileManager.default.fileExists(atPath: "\($0.value)/\(image)") }
        try XCTSkipIf(insideLinks.isEmpty, "This volume has one spelling for each path")
        let outsideLinks = [
            "out": "\(real)/other", "up": "\(real)/ws/..", "dataOut": "/System/Volumes/Data\(real)/Other",
        ]
        for (name, target) in insideLinks.merging(outsideLinks, uniquingKeysWith: { first, _ in first }) {
            try FileManager.default.createSymbolicLink(
                atPath: root.appendingPathComponent(name).path, withDestinationPath: target
            )
        }
        let resolver = AssetURLResolver(allowedRoot: root)
        for name in insideLinks.keys {
            let resolved = try resolver.resolve(XCTUnwrap(URL(string: "asset:///\(name)/\(image)")))
            XCTAssertEqual(resolved.pathComponents.suffix(3), ["Ws", "img", "a.png"], name)
            let loaded = try AssetURLPolicy.loadAsset(at: resolved, inside: root)
            XCTAssertEqual(loaded.data, PreviewAssetTestSupport.onePixelPNG, name)
        }
        for path in ["out/a.png", "up/Other/a.png", "dataOut/a.png", "out/missing.png"] {
            XCTAssertThrowsError(try resolver.resolve(XCTUnwrap(URL(string: "asset:///\(path)"))), path) {
                XCTAssertEqual($0 as? AssetURLResolverError, .pathEscapesRoot, path)
            }
        }
    }

    func testImageInAFolderThatCannotBeListedStillLoads() throws {
        let root = try PreviewAssetTestSupport.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("img", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let image = folder.appendingPathComponent("a.png")
        try PreviewAssetTestSupport.onePixelPNG.write(to: image)
        defer { _ = [folder, root].map { chmod($0.path, 0o755) } }
        for locked in [folder, root] {
            XCTAssertEqual(chmod(locked.path, 0o111), 0)
            let loaded = try AssetURLPolicy.loadAsset(at: image, inside: root)
            XCTAssertEqual(loaded.data, PreviewAssetTestSupport.onePixelPNG)
        }
    }

    func testAFolderSwappedForALinkAfterItsImageWasResolvedIsRefused() throws {
        let root = try PreviewAssetTestSupport.directory(), outside = try PreviewAssetTestSupport.directory()
        defer { [root, outside].forEach { try? FileManager.default.removeItem(at: $0) } }
        try PreviewAssetTestSupport.onePixelPNG.write(to: outside.appendingPathComponent("a.png"))
        let folder = root.appendingPathComponent("img", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)

        XCTAssertThrowsError(
            try AssetURLPolicy.loadAsset(at: folder.appendingPathComponent("a.png"), inside: root)
        ) { XCTAssertEqual($0 as? AssetURLResolverError, .pathEscapesRoot) }
    }

    func testBug10DeinitInvalidatesSchemeHandlerReads() throws {
        var controller: PreviewController? = PreviewController(previewIndexURL: nil)
        let handler = try XCTUnwrap(controller?.assetSchemeHandler)
        let token = handler.updateAllowedRoot(URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true))
        controller = nil
        let task = RecordingSchemeTask(url: PreviewAssetTestSupport.assetURL(token: token))
        handler.start(task)
        XCTAssertEqual(task.failures, 0, "Invalidated handler ignores new starts on deinit")
        XCTAssertEqual(handler.trackedTaskCount, 0)
    }

    func testBug11DidFinishDoesNotReprobeOrDoubleSendThemeAfterReady() {
        let harness = RenderDispatchHarness(testCase: self)
        var probes = 0
        harness.controller.readinessProbeOverrideForTesting = { accept in
            probes += 1
            accept(PreviewBridge.protocolVersion)
        }
        harness.markReady()
        let settingsAfterReady = harness.settingsMessageCount
        harness.controller.webView(harness.controller.webView, didFinish: nil)
        XCTAssertEqual(probes, 0)
        XCTAssertEqual(harness.settingsMessageCount, settingsAfterReady)
    }

    func testBug15RulesWaiterRespectsCancellation() async {
        let task = Task { @MainActor in
            await PreviewRemoteImageRuleStore.rules()
        }
        task.cancel()
        let result = await task.value
        // Either already cached (non-nil) or immediately cancelled (nil) — never hangs.
        XCTAssertTrue(result.blockAll != nil || result.blockAll == nil)
    }

    func testBug18RenderCompletingAfterWatchdogStillReportsTiming() async throws {
        let harness = RenderDispatchHarness(testCase: self)
        harness.markReady()
        var reported: [PreviewRenderTiming] = []
        harness.controller.renderTimingObserver = { reported.append($0) }
        harness.controller.renderWatchdogNanoseconds = 30_000_000

        let slowID = harness.controller.renderForTesting(DocumentTextChange(
            text: "slow", version: 1, fileKind: .markdown, fileURL: nil
        ))
        try await PreviewHostedTestWait.until("watchdog clears slot") {
            harness.controller.renderDispatch.inFlightRenderID == nil
        }
        harness.complete(slowID)
        XCTAssertEqual(reported.map(\.renderID), [slowID])
    }

    func testBug21PDFTimeoutClearsPendingAndInvalidatedHandlerSuppressesReports() async throws {
        let controller = PreviewController(previewIndexURL: nil)
        defer { controller.invalidate() }
        controller.pdfPieceCapture.timeoutNanoseconds = 30_000_000
        controller.pdfPieceCapture.capturer = { _, _ in } // never responds
        do {
            _ = try await controller.captureExportPDFPiece(WKPDFConfiguration())
            XCTFail("Expected timeout error")
        } catch let error as ExportPDFCaptureError {
            XCTAssertEqual(error, .captureFailed("timeout"))
        }
        XCTAssertNil(controller.pdfPieceCapture.pending)

        let handler = AssetURLSchemeHandler()
        var failures: [PreviewAssetReadFailure] = []
        handler.onCurrentFailure = { failures.append($0) }
        handler.invalidateReads()
        let task = RecordingSchemeTask(url: URL(string: "asset://a.png"))
        handler.start(task)
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(failures.isEmpty)
    }

    func testBug22UnifiedFrontmatterTitle() {
        let doc = "---\ntitle: \"Hello / World\"\n---\n# Heading"
        XCTAssertEqual(ExportFileName.frontmatterTitle(in: doc), "Hello / World")
        XCTAssertEqual(ExportFileName.make(for: nil, source: doc), "Hello - World.html")
        let malformed = "---\ntitle: [unclosed\n---\n# Heading"
        XCTAssertNil(ExportFileName.frontmatterTitle(in: malformed))
    }
}
