@testable import EditorKit
import Foundation
import MarkdownCore
@testable import Plainsong
import WorkspaceKit
import XCTest

/// New File never empties a file whose unsaved text is still in memory, however the save panel
/// spells it. No window shows the owner in these tests, so WD1 has no window to bring forward.
extension WindowOpenRoutingAppTests {
    func testNewFileRefusesAFileAnUnshownConflictOwns() throws {
        let owned = try makeUnshownConflict(at: write("A.md", "alpha"))

        try assertNewFileIsRefused(at: owned.file, owner: owned)
    }

    func testNewFileRefusesAnotherLetterCaseOfAFileAnUnshownConflictOwns() throws {
        let owned = try makeUnshownConflict(at: write("a.md", "alpha"))
        try skipUnlessLetterCaseIsIgnored(beside: owned.file)

        try assertNewFileIsRefused(at: sibling("A.md", of: owned.file), owner: owned)
    }

    func testNewFileRefusesBothUnicodeSpellingsOfAFileAnUnshownConflictOwns() throws {
        for (index, name) in ["\u{E9}.md", "\u{304C}.md"].enumerated() {
            let folder = try makeFolder("names-\(index)")
            let onDisk = try createFile(named: name, in: folder, text: "alpha")
            XCTAssertEqual(Array(onDisk.lastPathComponent.utf8), Array(name.utf8), "the disk keeps the composed name")
            let owned = try makeUnshownConflict(at: onDisk)

            try assertNewFileIsRefused(at: onDisk, owner: owned)
            let decomposed = folder.appendingPathComponent(name.decomposedStringWithCanonicalMapping)
            try assertNewFileIsRefused(at: decomposed, owner: owned)
        }
    }

    func testNewFileRefusesAFileAnUnshownConflictOwnsThroughASymlinkedParent() throws {
        let folder = try makeFolder("real")
        let owned = try makeUnshownConflict(at: createFile(named: "a.md", in: folder, text: "alpha"))
        let alias = sibling("alias", of: folder)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)

        try assertNewFileIsRefused(at: alias.appendingPathComponent("a.md"), owner: owned)
    }

    /// An editor that saves by replacing the file leaves the owner with the old identity, so
    /// only the location still names it.
    func testNewFileRefusesAnotherLetterCaseAfterTheFileWasReplacedOnDisk() throws {
        let owned = try makeUnshownConflict(at: write("a.md", "alpha"))
        try skipUnlessLetterCaseIsIgnored(beside: owned.file)
        let before = try fileNumber(of: owned.file)
        let staged = try write("staged.md", "theirs")
        XCTAssertEqual(rename(staged.path, owned.file.path), 0)
        XCTAssertNotEqual(try fileNumber(of: owned.file), before)

        try assertNewFileIsRefused(at: sibling("A.md", of: owned.file), owner: owned)
    }

    /// Another process moved the file, so only the physical identity still names it.
    func testNewFileRefusesTheNewNameOfAMovedFileAnUnshownConflictOwns() throws {
        let owned = try makeUnshownConflict(at: write("a.md", "alpha"))
        let moved = sibling("elsewhere.md", of: owned.file)
        XCTAssertEqual(rename(owned.file.path, moved.path), 0)

        try assertNewFileIsRefused(at: moved, owner: owned)
    }

    /// The editor still holds marked text for the previous document. Its model is clean
    /// until the editor publishes that input.
    func testNewFileProtectsPendingInputBeforeRequestingAWindow() throws {
        let file = try write("A.md", "alpha")
        let other = try write("Other.md", "other")
        let (binding, installation) = try leavePendingInput(in: file, showing: other)
        defer { binding.onLifecycle(.revoked(installation)) }

        primary.createNewFile(at: file)

        XCTAssertEqual(sceneRequests, 0)
        XCTAssertEqual(primary.presentedError?.title, "Could Not Create File")
        XCTAssertEqual(try text(of: file), "alpha")
        XCTAssertEqual(primary.shownSession.text, "other")

        // Cancelling the composition leaves a saved document, so the same choice now works.
        binding.sourceContract.pendingSource(.abandoned(installation))
        primary.dismissError()
        primary.createNewFile(at: file)
        XCTAssertNil(primary.presentedError)
        XCTAssertEqual(sceneRequests, 1)
        XCTAssertEqual(try text(of: file), "")
    }

    func testNewFileRechecksPendingInputWhenTheWindowAttaches() throws {
        let file = try write("A.md", "alpha")
        let other = try write("Other.md", "other")
        try primary.open(url: other, rememberAsLastOpened: false, preserveWorkspace: false)
        attachesScenesImmediately = false
        primary.createNewFile(at: file)
        XCTAssertEqual(sceneRequests, 1)

        let (binding, installation) = try leavePendingInput(in: file, showing: other)
        defer { binding.onLifecycle(.revoked(installation)) }
        let opened = attachNextScene()

        XCTAssertFalse(KeyWindowRouter.shared.hasAttachedWindow(opened))
        XCTAssertEqual(primary.presentedError?.title, "Could Not Create File")
        XCTAssertEqual(try text(of: file), "alpha")
        XCTAssertEqual(primary.shownSession.text, "other")
        let edit = EditorDocumentSourcePublication(
            installation: installation,
            base: binding.sourceContract.snapshot(),
            source: "alpha 字"
        )
        guard case .accepted = binding.sourceContract.publish(edit) else {
            return XCTFail("The original editor must still be able to commit its pending input")
        }
        binding.sourceContract.pendingSource(.synchronized(installation))
        primary.flushAutosaveIfNeeded()
        XCTAssertEqual(try text(of: file), "alpha 字")
        XCTAssertEqual(try text(of: other), "other")
    }

    func testNewFileRefusesAnOwnerThatBecameUnsavedWhileTheWindowOpened() throws {
        let file = try write("a.md", "alpha")
        try skipUnlessLetterCaseIsIgnored(beside: file)
        try primary.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false)
        let session = primary.shownSession
        let other = try write("Other.md", "other")
        try primary.open(url: other, rememberAsLastOpened: false, preserveWorkspace: true)
        XCTAssertFalse(session.isDirty)
        attachesScenesImmediately = false
        primary.createNewFile(at: sibling("A.md", of: file))
        XCTAssertEqual(sceneRequests, 1, "a clean owner does not stop the request")

        // The first window goes back to the file, edits it into a conflict and leaves it again.
        try primary.open(url: file, rememberAsLastOpened: false, preserveWorkspace: true)
        XCTAssertTrue(primary.shownSession === session)
        primary.replaceDocumentText("alpha mine", in: session)
        let stateURL = try XCTUnwrap(primary.sessionStateURL(for: session))
        primary.pendingExternalTexts[stateURL] = "theirs"
        try primary.open(url: other, rememberAsLastOpened: false, preserveWorkspace: true)
        XCTAssertTrue(session.isDirty)
        XCTAssertFalse(primary.registry.isShownByAnyWindow(session))
        let opened = attachNextScene()

        XCTAssertEqual(try text(of: file), "alpha")
        XCTAssertEqual(session.text, "alpha mine")
        XCTAssertTrue(session.isDirty)
        XCTAssertFalse(KeyWindowRouter.shared.hasAttachedWindow(opened), "the blank window closed")
        XCTAssertEqual(primary.presentedError?.title, "Could Not Create File")
        XCTAssertEqual(primary.shownSession.text, "other")
    }

    // MARK: - Documents that do not block New File

    func testNewFileReplacesAFileWhoseUnshownDocumentIsSaved() async throws {
        let file = try write("A.md", "alpha")
        try primary.open(url: file, rememberAsLastOpened: false, preserveWorkspace: false)
        let session = primary.shownSession
        try primary.open(url: write("Other.md", "other"), rememberAsLastOpened: false, preserveWorkspace: true)
        XCTAssertFalse(session.isDirty)
        XCTAssertTrue(primary.registry.isWarmSession(session))
        let empty = try openNewWindow()

        empty.createNewFile(at: file)

        XCTAssertNil(empty.presentedError)
        XCTAssertEqual(try text(of: file), "")
        XCTAssertEqual(empty.shownSession.fileURL?.lastPathComponent, "A.md")
        // The kept document reopens and then reads the disk again.
        try await waitUntil("the saved document reloads the empty file") { empty.shownSession.text.isEmpty }
        XCTAssertFalse(empty.shownSession.isDirty)
    }

    func testNewFileIgnoresUnsavedDocumentsThatDoNotOwnTheChosenFile() throws {
        let untitled = DocumentSession(text: "draft")
        untitled.replaceText("draft edited")
        primary.setCurrentDocument(untitled)
        primary.retainUnanchoredManagedSessionOwnership(for: untitled)
        // No window shows this one, or WD1 would answer for it.
        let gone = try sibling("gone.md", of: write("Other.md", "other"))
        let unproven = DocumentSession(text: "kept", url: gone)
        unproven.replaceText("kept edited")
        primary.registry.setWarmSession(unproven, at: gone)
        primary.retainUnanchoredManagedSessionOwnership(for: unproven)
        guard case .unavailable? = primary.unanchoredManagedSessionOwnershipProofs[ObjectIdentifier(unproven)] else {
            return XCTFail("a document whose file cannot be read has no ownership proof")
        }
        let conflict = sibling("C.md", of: gone)
        try Data("old".utf8).write(to: conflict)
        let empty = try openNewWindow()

        empty.createNewFile(at: conflict)

        XCTAssertNil(empty.presentedError)
        XCTAssertEqual(try text(of: conflict), "")
        XCTAssertEqual(empty.shownSession.fileURL?.lastPathComponent, "C.md")
        XCTAssertEqual(untitled.text, "draft edited")
        XCTAssertEqual(unproven.text, "kept edited")

        // The same document does own its own path, under any spelling of the folder.
        let folder = gone.deletingLastPathComponent()
        let alias = folder.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        let second = try openNewWindow()
        second.createNewFile(at: alias.appendingPathComponent("gone.md"))
        XCTAssertEqual(second.presentedError?.title, "Could Not Create File")
        XCTAssertFalse(FileManager.default.fileExists(atPath: gone.path))
    }

    // MARK: - Helpers

    private func leavePendingInput(
        in file: URL,
        showing other: URL
    ) throws -> (AppEditorDocumentBinding, EditorDocumentBindingInstallation) {
        try primary.open(url: file, rememberAsLastOpened: false, preserveWorkspace: true)
        let session = primary.shownSession
        let binding = primary.editorDocumentBinding(for: session)
        let installation = EditorDocumentBindingInstallation(
            bindingID: binding.id,
            installationID: EditorDocumentBindingInstallationID()
        )
        binding.onLifecycle(.installed(installation))
        binding.sourceContract.pendingSource(.began(installation))
        try primary.open(url: other, rememberAsLastOpened: false, preserveWorkspace: true)
        XCTAssertFalse(primary.registry.isShownByAnyWindow(session))
        XCTAssertFalse(session.isDirty)
        XCTAssertTrue(primary.hasPendingEditorSource(for: session))
        return (binding, installation)
    }

    private struct UnshownConflict {
        let file: URL
        let session: DocumentSession
        let stateURL: URL
    }

    /// Opens `file`, edits it, lets another program change it on disk, and shows another
    /// document. The unresolved conflict stops autosave, so the unsaved text stays in memory.
    private func makeUnshownConflict(at file: URL) throws -> UnshownConflict {
        try primary.open(url: file, rememberAsLastOpened: false, preserveWorkspace: true)
        let session = primary.shownSession
        primary.replaceDocumentText("alpha mine", in: session)
        let stateURL = try XCTUnwrap(primary.sessionStateURL(for: session))
        let handle = try FileHandle(forWritingTo: file)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("theirs".utf8))
        try handle.close()
        primary.pendingExternalTexts[stateURL] = "theirs"
        try primary.open(url: write("Other.md", "other"), rememberAsLastOpened: false, preserveWorkspace: true)
        XCTAssertTrue(primary.registry.isWarmSession(session, at: stateURL))
        XCTAssertFalse(primary.registry.isShownByAnyWindow(session))
        XCTAssertTrue(session.isDirty)
        return UnshownConflict(file: file, session: session, stateURL: stateURL)
    }

    private func assertNewFileIsRefused(
        at chosen: URL,
        owner: UnshownConflict,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let empty = try openNewWindow()

        empty.createNewFile(at: chosen)

        XCTAssertEqual(try text(of: chosen), "theirs", "the file on disk is untouched", file: file, line: line)
        XCTAssertEqual(owner.session.text, "alpha mine", file: file, line: line)
        XCTAssertTrue(owner.session.isDirty, file: file, line: line)
        XCTAssertEqual(primary.pendingExternalTexts[owner.stateURL], "theirs", file: file, line: line)
        let obstructions = empty.emptyWorkspaceWindowObstructions()
        XCTAssertEqual(obstructions, [], "the window took no document", file: file, line: line)
        XCTAssertEqual(empty.presentedError?.title, "Could Not Create File", file: file, line: line)
    }

    private func skipUnlessLetterCaseIsIgnored(beside url: URL) throws {
        let isCaseSensitive = try WorkspaceNoFollowItemInspector.parentIsCaseSensitive(
            of: WorkspaceFileSystemLocation(fileURL: url)
        )
        try XCTSkipIf(isCaseSensitive, "this volume keeps names that differ only by case apart")
    }

    private func sibling(_ name: String, of url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(name)
    }

    private func makeFolder(_ name: String) throws -> URL {
        let folder = try sibling(name, of: write("anchor.md", ""))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func text(of url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    private func fileNumber(of url: URL) throws -> NSNumber? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber
    }
}

/// Creates `name` with exactly its bytes, as git and other editors do, and returns the URL a
/// folder listing gives for it. Foundation's own writers store a decomposed name instead.
@MainActor
func createFile(named name: String, in folder: URL, text: String) throws -> URL {
    let path = folder.path(percentEncoded: false)
    let separator = path.hasSuffix("/") ? "" : "/"
    let descriptor = (path + separator + name).withCString { open($0, O_CREAT | O_EXCL | O_WRONLY, 0o600) }
    guard descriptor >= 0 else { throw CocoaError(.fileWriteUnknown) }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    try handle.write(contentsOf: Data(text.utf8))
    try handle.close()
    let listed = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    return try XCTUnwrap(listed.first { Array($0.lastPathComponent.utf8) == Array(name.utf8) })
}
