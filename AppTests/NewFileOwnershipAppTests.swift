@testable import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// File > New may replace a file that exists, but never one whose unsaved text is still in
/// memory. The save panel can spell that file in several ways.
@MainActor
final class NewFileOwnershipAppTests: XCTestCase {
    func testNewFileRefusesAnotherLetterCaseOfAnUnsavedFile() throws {
        let file = try write("Notes.md", "on disk")
        let chosen = sibling("notes.md", of: file)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: chosen.path), "this volume tells letter case apart")

        try assertNewFileIsRefused(at: chosen, forUnsavedTextOf: file)
    }

    /// Foundation URLs decompose names. The folder tree and other programs keep a composed one.
    func testNewFileRefusesBothUnicodeFormsOfAnUnsavedFile() throws {
        for chosenName in ["caf\u{E9}.md", "cafe\u{301}.md"] {
            let folder = try WorkspaceFileSystemRootAuthority(rootURL: makeFolder())
            let file = try folder.location(relativePath: "caf\u{E9}.md").fileURL
            let descriptor = Darwin.open(file.path(percentEncoded: false), O_CREAT | O_EXCL | O_WRONLY, 0o644)
            XCTAssertGreaterThanOrEqual(descriptor, 0)
            XCTAssertEqual(Darwin.write(descriptor, "on disk", 7), 7)
            Darwin.close(descriptor)
            let chosen = try folder.location(relativePath: chosenName).fileURL
            try XCTSkipUnless(FileManager.default.fileExists(atPath: chosen.path), "this volume tells the forms apart")

            try assertNewFileIsRefused(at: chosen, forUnsavedTextOf: file)
        }
    }

    func testNewFileRefusesAnUnsavedFileThroughAnotherNameOfItsFolder() throws {
        let file = try write("Notes.md", "on disk")
        let folder = file.deletingLastPathComponent()
        let alias = try makeFolder().appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)

        try assertNewFileIsRefused(at: alias.appendingPathComponent("Notes.md"), forUnsavedTextOf: file)
    }

    /// Another program moved the file, so only its identity still tells whose text it is.
    func testNewFileRefusesTheNewNameOfAnUnsavedFileThatMoved() throws {
        let file = try write("Notes.md", "on disk")
        let moved = sibling("Moved.md", of: file)
        let appState = try openWithUnsavedText(file)
        let (binding, installation) = installEditor(for: appState.shownSession, in: appState)
        defer { binding.onLifecycle(.revoked(installation)) }
        try FileManager.default.moveItem(at: file, to: moved)

        assertRefusedForUnsavedText(try appState.createEmptyFileAndOpen(at: moved))
        XCTAssertEqual(try String(contentsOf: moved, encoding: .utf8), "on disk")
        XCTAssertEqual(appState.shownSession.text, "unsaved")
    }

    /// Nothing could be read when the document was kept, so it has only the URL it was given,
    /// here through another name of the folder.
    func testNewFileRefusesAMissingFileWhoseUnsavedTextIsStillOpen() throws {
        let folder = try makeFolder()
        let alias = try makeFolder().appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        let session = DocumentSession(text: "kept", url: alias.appendingPathComponent("Gone.md"), fileKind: .markdown)
        session.replaceText("unsaved")
        let appState = AppState(shownSession: session, shouldRestoreLastOpenedFile: false)
        appState.retainUnanchoredManagedSessionOwnership(for: session)
        XCTAssertNil(appState.retainedManagedSessionLocation(for: session))
        let chosen = folder.appendingPathComponent("Gone.md")

        assertRefusedForUnsavedText(try appState.createEmptyFileAndOpen(at: chosen))

        XCTAssertFalse(FileManager.default.fileExists(atPath: chosen.path))
        XCTAssertTrue(appState.shownSession === session)
    }

    /// The panel makes the window lose key status, which saves what can be saved. In the running
    /// app an undecided outside change stops that save. The other program replaced the file, so
    /// only its name still tells whose text it is.
    func testNewFileRefusesAFileWithAnUndecidedOutsideChangeInALiveEditor() throws {
        let file = try write("Notes.md", "on disk")
        let chosen = sibling("notes.md", of: file)
        try XCTSkipUnless(FileManager.default.fileExists(atPath: chosen.path), "this volume tells letter case apart")
        let appState = try openWithUnsavedText(file)
        let session = appState.shownSession
        let (binding, installation) = installEditor(for: session, in: appState)
        defer { binding.onLifecycle(.revoked(installation)) }
        let theirs = sibling("theirs.md", of: file)
        try Data("theirs".utf8).write(to: theirs)
        XCTAssertEqual(rename(theirs.path, file.path), 0)
        try appState.pendingExternalTexts[XCTUnwrap(appState.sessionStateURL(for: session))] = "theirs"
        appState.flushAutosaveIfNeeded()
        XCTAssertTrue(session.isDirty)

        assertRefusedForUnsavedText(try appState.createEmptyFileAndOpen(at: chosen))

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "theirs")
        XCTAssertTrue(appState.shownSession === session)
    }

    /// Text that an input method is still composing is not in the document yet, so the
    /// document looks saved.
    func testNewFileRefusesAFileWhoseEditorStillHoldsInput() throws {
        let file = try write("Notes.md", "on disk")
        let appState = AppState(shouldRestoreLastOpenedFile: false)
        try appState.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false)
        let session = appState.shownSession
        let (binding, installation) = installEditor(for: session, in: appState)
        defer { binding.onLifecycle(.revoked(installation)) }
        binding.sourceContract.pendingSource(.began(installation))
        XCTAssertFalse(session.isDirty)

        XCTAssertThrowsError(try appState.createEmptyFileAndOpen(at: file)) { error in
            guard case AppStateError.pendingEditorSource = error else {
                return XCTFail("refused for another reason: \(error)")
            }
        }
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "on disk")
        XCTAssertTrue(appState.shownSession === session)
    }

    // MARK: - Files that New File still replaces

    func testNewFileStillReplacesAFileWhoseDocumentIsSaved() throws {
        let file = try write("Notes.md", "on disk")
        let appState = AppState(shouldRestoreLastOpenedFile: false)
        try appState.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false)

        try appState.createEmptyFileAndOpen(at: file)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "")
        XCTAssertEqual(appState.shownSession.fileURL?.lastPathComponent, "Notes.md")
        XCTAssertEqual(appState.shownSession.text, "")
    }

    func testNewFileSavesTheUnsavedTextOfAnotherFileAndReplacesTheChosenOne() throws {
        let file = try write("Notes.md", "on disk")
        let chosen = sibling("Notes 2.md", of: file)
        try Data("old".utf8).write(to: chosen)
        let appState = try openWithUnsavedText(file)

        try appState.createEmptyFileAndOpen(at: chosen)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "unsaved")
        XCTAssertEqual(try String(contentsOf: chosen, encoding: .utf8), "")
        XCTAssertEqual(appState.shownSession.fileURL?.lastPathComponent, "Notes 2.md")
    }

    // MARK: - Helpers

    private func assertNewFileIsRefused(
        at chosen: URL,
        forUnsavedTextOf file: URL,
        line: UInt = #line
    ) throws {
        let appState = try openWithUnsavedText(file)
        let session = appState.shownSession

        assertRefusedForUnsavedText(try appState.createEmptyFileAndOpen(at: chosen), line: line)

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "on disk", line: line)
        XCTAssertTrue(appState.shownSession === session, line: line)
        XCTAssertEqual(session.text, "unsaved", line: line)
        XCTAssertTrue(session.isDirty, line: line)
    }

    /// A later step can refuse too, for example the close, so the reason matters.
    private func assertRefusedForUnsavedText(_ newFile: @autoclosure () throws -> Void, line: UInt = #line) {
        XCTAssertThrowsError(try newFile(), line: line) { error in
            guard case AppStateError.duplicateSessionOwnership = error else {
                return XCTFail("refused for another reason: \(error)", line: line)
            }
        }
    }

    private func openWithUnsavedText(_ file: URL) throws -> AppState {
        let appState = AppState(shouldRestoreLastOpenedFile: false)
        try appState.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false)
        appState.replaceDocumentText("unsaved")
        XCTAssertTrue(appState.shownSession.isDirty)
        return appState
    }

    private func installEditor(
        for session: DocumentSession,
        in appState: AppState
    ) -> (AppEditorDocumentBinding, EditorDocumentBindingInstallation) {
        let binding = appState.editorDocumentBinding(for: session)
        let installation = EditorDocumentBindingInstallation(
            bindingID: binding.id,
            installationID: EditorDocumentBindingInstallationID()
        )
        binding.onLifecycle(.installed(installation))
        return (binding, installation)
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NewFileOwnershipAppTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func write(_ name: String, _ text: String) throws -> URL {
        let file = try makeFolder().appendingPathComponent(name)
        try Data(text.utf8).write(to: file)
        return file
    }

    private func sibling(_ name: String, of file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(name)
    }
}
