import Foundation
import PDFKit
@testable import Plainsong
import XCTest
import zlib

extension ExportPDFWorkerAppTests {
    func testFileExportsOmitUnsupportedAliasesAndKeepTheContainedRasterLink() async throws {
        let source = """
        ![Blocked vector](blocked.svg)

        ![Legal link](legal.png)

        ![Blocked text](assets/blocked.txt)
        """
        let fixture = try ExportHTMLCommandAppTests().makeFixture(text: source)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        for (name, target) in [
            ("blocked.svg", "assets/pixel.png"), ("legal.png", "assets/pixel.png"), ("assets/blocked.txt", "pixel.png"),
        ] {
            try FileManager.default.createSymbolicLink(
                atPath: fixture.root.appendingPathComponent(name).path, withDestinationPath: target
            )
        }
        let html = fixture.exportsDirectory.appendingPathComponent("aliases.html")
        let pdf = fixture.exportsDirectory.appendingPathComponent("aliases.pdf")
        let recorder = fixture.record(returning: [html, pdf])
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsHTML()).value
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsPDF()).value
        XCTAssertEqual(recorder.results.count, 2)
        for result in recorder.results {
            guard case .exported(_, 2, []) = result.result else {
                return XCTFail("Expected only the legal image link to embed, got \(result.result)")
            }
        }
        let markup = try String(contentsOf: html, encoding: .utf8)
        let png = try Data(contentsOf: fixture.root.appendingPathComponent("assets/pixel.png"))
        XCTAssertTrue(markup.contains("data:image/png;base64,\(png.base64EncodedString())"))
        XCTAssertTrue(markup.contains(#"aria-label="Blocked vector""#))
        XCTAssertTrue(markup.contains(#"aria-label="Blocked text""#))
        let text = try XCTUnwrap(PDFDocument(url: pdf)?.string).filter { !$0.isWhitespace }
        XCTAssertTrue(text.contains("Blockedvector"))
        XCTAssertTrue(text.contains("Blockedtext"))
    }

    func testLargeImageSetUsesOneTransferPerFileAndStillEnforcesBothBudgets() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PLAINSONG_EXPORT_IMAGE_BUDGET"] == "1")
        // Distinct paths totaling 136 MiB must fit the 256 MiB transfer budget.
        // Only the first four images fit the separate 32 MiB embed limit.
        try await exerciseImageBudget(count: 17)
        try await exerciseImageBudget(count: 33)
    }

    private func exerciseImageBudget(count: Int) async throws {
        let names = (1 ... count).map { "assets/picture-\($0).png" }
        let source = names.map { "![Picture](\($0))\n\n" }.joined()
        let fixture = try ExportHTMLCommandAppTests().makeFixture(text: source)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let png = try eightMiBImage(in: fixture.root)
        for name in names {
            try png.write(to: fixture.root.appendingPathComponent(name))
        }
        let html = fixture.exportsDirectory.appendingPathComponent("images.html")
        let pdf = fixture.exportsDirectory.appendingPathComponent("images.pdf")
        let recorder = fixture.record(returning: [html, pdf])
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsHTML()).value
        try await XCTUnwrap(fixture.appState.exportCurrentDocumentAsPDF()).value
        XCTAssertEqual(recorder.results.count, 2)
        for result in recorder.results {
            if count == 33 {
                XCTAssertEqual(result.result, .stopped(.imageTransferLimit))
            } else if case .exported(_, 13, []) = result.result {
                continue
            } else {
                XCTFail("Expected four embedded images, got \(result.result)")
            }
        }
        for file in [html, pdf] {
            XCTAssertEqual(FileManager.default.fileExists(atPath: file.path), count == 17)
        }
    }

    private func eightMiBImage(in root: URL) throws -> Data {
        let png = try Data(contentsOf: root.appendingPathComponent("assets/pixel.png"))
        // Add an ancillary chunk before IEND. The raster stays tiny while the
        // parent and renderer transport an actual eight MiB PNG on each read.
        let length = 8 * 1024 * 1024 - png.count - 12
        let chunk = Data("psNg".utf8) + Data(repeating: 0, count: length)
        let checksum = chunk.withUnsafeBytes {
            UInt32(crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, UInt32($0.count)))
        }
        var padded = Data(png.dropLast(12))
        withUnsafeBytes(of: UInt32(length).bigEndian) { padded.append(contentsOf: $0) }
        padded.append(chunk)
        withUnsafeBytes(of: checksum.bigEndian) { padded.append(contentsOf: $0) }
        padded.append(png.suffix(12))
        return padded
    }
}
