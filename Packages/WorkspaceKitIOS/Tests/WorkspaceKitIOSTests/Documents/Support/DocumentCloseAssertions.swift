@testable import WorkspaceKitIOS
import XCTest

/// Closing must keep the snapshot as a recovery draft without closing the provider: the
/// draft can be the only copy of `source`.
@MainActor
func assertCloseRetainsDraft(
    _ harness: DocumentIOHarness,
    _ handle: IOSDocumentHandle,
    source: String,
    port: ScriptedFilePort,
    file: StaticString = #filePath,
    line: UInt = #line
) async throws {
    guard case .retained = try await harness.store.close(handle.identity) else {
        return XCTFail("closing discarded what can be the only copy", file: file, line: line)
    }
    XCTAssertEqual(port.closeCalls, 0, file: file, line: line)
    XCTAssertTrue(port.written.isEmpty, file: file, line: line)
    let drafts = await harness.store.recoveryList()
    XCTAssertTrue(drafts.records.contains { $0.source == source }, file: file, line: line)
}
