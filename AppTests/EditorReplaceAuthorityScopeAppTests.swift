import Combine
import Foundation
import MarkdownCore
@testable import Plainsong
import XCTest

/// `docs/window-state-gates.md` §3.2: every window shares one generation, and an event moves
/// it past a current plan only when it concerns that plan's window or document.
@MainActor
final class EditorReplaceAuthorityScopeAppTests: XCTestCase {
    private var older: WindowStatePartitionFixture!
    private var newer: WindowStatePartitionFixture!

    /// Two windows of one registry, each showing its own file.
    override func setUp() async throws {
        KeyWindowRouter.shared.resetForTesting()
        older = try WindowStatePartitionFixture.make(testCase: self)
        let location = try older.location.rootAuthority.location(relativePath: "other.md")
        try Data("hit two".utf8).write(to: location.fileURL)
        let sibling = older.appState.makeSiblingFacade(admitsFileOperations: true)
        sibling.shownSession = DocumentSession(text: "hit two", url: location.fileURL, fileKind: .markdown)
        newer = WindowStatePartitionFixture(appState: sibling, location: location)
    }

    override func tearDown() async throws {
        older = nil
        newer = nil
        KeyWindowRouter.shared.resetForTesting()
        WindowOpenAdmission.resetForTesting()
    }

    /// Each of the 16 inputs, written by the older window about its own document.
    func testAnotherWindowsInputsLeaveTheCurrentPlanAlone() throws {
        let registry = newer.appState.registry
        var enablementChanges = 0
        let changes = registry.menuEnablementDidChange.sink { enablementChanges += 1 }
        defer { changes.cancel() }
        let mutations = try older.authorityInputMutations().filter { $0.path == "façade" }
        XCTAssertEqual(mutations.count, 16)
        registry.replaceAuthority.willCapturePlan(in: newer.appState.editorFindHost, for: newer.appState.shownSession)
        let generation = registry.replaceAuthority.generation

        for mutation in mutations {
            mutation.apply(older.appState)
            XCTAssertEqual(registry.replaceAuthority.generation, generation, mutation.input)
        }
        XCTAssertGreaterThanOrEqual(enablementChanges, 12, "every registry input still refreshes the menus")

        registry.replaceAuthority.advance()
        older.appState.advanceEditorReplaceAuthorityGeneration()
        XCTAssertEqual(registry.replaceAuthority.generation, generation + 2, "no plan is current any more")
    }

    /// The fence behind a blocked message can clear while the generation stays.
    func testInputsThatLeaveThePlanAloneStillRecheckEveryBlockedMessage() {
        let registry = newer.appState.registry
        let hosts = [older.appState.editorFindHost, newer.appState.editorFindHost]
        for host in hosts {
            host.replaceStatus = EditorReplaceStatus(
                kind: .blocked, text: "blocked", blockedReason: .detachedRecoveryAuthority
            )
            host.isBlockedStatusCheckPending = false
        }
        registry.replaceAuthority.willCapturePlan(in: newer.appState.editorFindHost, for: newer.appState.shownSession)
        let generation = registry.replaceAuthority.generation

        registry.detachedSessionURLs.insert(older.location.fileURL)

        XCTAssertEqual(registry.replaceAuthority.generation, generation)
        XCTAssertEqual(hosts.map(\.isBlockedStatusCheckPending), [true, true])
    }

    /// The same inputs about the plan's document or window advance, whichever window writes a
    /// registry map.
    func testInputsAboutTheCurrentPlanAdvanceFromEitherWindow() throws {
        let authority = newer.appState.registry.replaceAuthority
        let session = newer.appState.shownSession
        let windowInputs = Set(newer.windowAuthorityWrites().map(\.input))
        for writer in [older.appState, newer.appState] {
            for mutation in try newer.authorityInputMutations() where mutation.path == "façade" {
                guard writer === newer.appState || !windowInputs.contains(mutation.input) else { continue }
                authority.willCapturePlan(in: newer.appState.editorFindHost, for: session)
                let generation = authority.generation
                mutation.apply(writer)
                if mutation.input == "pendingExternalReloadApplications" {
                    // The fixture clears an entry that is not there, which concerns nobody.
                    XCTAssertEqual(authority.generation, generation, mutation.input)
                } else {
                    XCTAssertGreaterThan(authority.generation, generation, mutation.input)
                }
            }
        }
    }

    /// A document shown in both windows: its older window's events count too.
    func testAWindowShowingThePlannedDocumentConcernsThePlan() {
        let authority = newer.appState.registry.replaceAuthority
        let session = newer.appState.shownSession
        authority.willCapturePlan(in: newer.appState.editorFindHost, for: session)
        let generation = authority.generation
        older.appState.advanceEditorReplaceAuthorityGeneration()
        XCTAssertEqual(authority.generation, generation)
        older.appState.shownSession = session
        XCTAssertEqual(authority.generation, generation + 1)
    }

    /// Moving an installation to another document concerns both documents.
    func testAnInstallationThatChangesDocumentConcernsBoth() throws {
        let registry = newer.appState.registry
        let session = newer.appState.shownSession
        let mutation = try XCTUnwrap(newer.authorityInputMutations().first {
            $0.input == "editorBindingInstallations" && $0.path == "façade"
        })
        mutation.apply(newer.appState)
        let installation = try XCTUnwrap(registry.editorBindingInstallations.first { $0.value === session }?.key)

        for owner in [older.appState.shownSession, session] {
            registry.replaceAuthority.willCapturePlan(in: newer.appState.editorFindHost, for: session)
            let generation = registry.replaceAuthority.generation
            registry.editorBindingInstallations[installation] = owner
            XCTAssertEqual(registry.replaceAuthority.generation, generation + 1)
        }
        registry.replaceAuthority.willCapturePlan(in: newer.appState.editorFindHost, for: session)
        let generation = registry.replaceAuthority.generation
        registry.editorBindingInstallations[installation] = session
        XCTAssertEqual(registry.replaceAuthority.generation, generation, "nothing changed")
    }

    /// A plan in a second window supersedes the first one's even without a key-window change.
    func testTwoWindowsNeverShareAGenerationForTheirPlans() {
        let authority = newer.appState.registry.replaceAuthority
        authority.willCapturePlan(in: older.appState.editorFindHost, for: older.appState.shownSession)
        let generation = authority.generation
        authority.willCapturePlan(in: older.appState.editorFindHost, for: older.appState.shownSession)
        XCTAssertEqual(authority.generation, generation, "one window's repeated press keeps it")
        authority.willCapturePlan(in: newer.appState.editorFindHost, for: newer.appState.shownSession)
        XCTAssertEqual(authority.generation, generation + 1)
    }

    /// With no open window nothing resolves a session's URL, so the plan becomes stale.
    func testInputsAdvancePastAnyPlanWhenNoWindowIsOpen() {
        let registry = newer.appState.registry
        registry.replaceAuthority.willCapturePlan(in: newer.appState.editorFindHost, for: newer.appState.shownSession)
        let generation = registry.replaceAuthority.generation
        KeyWindowRouter.shared.resetForTesting()
        registry.detachedSessionURLs.insert(older.location.fileURL)
        XCTAssertEqual(registry.replaceAuthority.generation, generation + 1)
    }
}
