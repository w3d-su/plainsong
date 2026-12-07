@testable import EditorKit
import Foundation
@testable import MarkdownCore
@testable import Plainsong
import XCTest

@MainActor
final class StalePublicationProbe: XCTestCase {
    func testStaleDeletionAtPublicationBoundary() {
        let base = "pA" + String(repeating: "a", count: 50000) + "Zs!"
        let current = String(base.dropLast()) + "?"
        for sample in 0 ..< 3 {
            let session = DocumentSession(text: base, fileKind: .markdown)
            let state = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
            let binding = state.editorDocumentBinding(for: session)
            let writer = EditorDocumentBindingInstallation(bindingID: binding.id, installationID: .init())
            binding.onLifecycle(.installed(writer))
            defer {
                binding.onLifecycle(.revoked(writer))
                state.autosaveTask?.cancel()
                session.statisticsTask?.cancel()
                state.completionWorkspaceTask?.cancel()
            }
            let snapshot = binding.sourceContract.snapshot()
            state.replaceDocumentText(current)
            XCTAssertEqual(session.version, snapshot.revision + 1)
            let proposal = EditorDocumentSourcePublication(installation: writer, base: snapshot, source: "pAZs!")
            let start = DispatchTime.now().uptimeNanoseconds
            let result = binding.sourceContract.publish(proposal)
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            XCTAssertEqual(result, .accepted(.init(source: "pAZs?", revision: snapshot.revision + 2),
                                             sourceWasReconciled: true))
            XCTAssertEqual(session.text, "pAZs?")
            print("STALE_PUBLICATION_50000_NS \(sample) \(elapsed)")
        }
    }
}
