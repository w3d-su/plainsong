import Darwin
import Foundation
import os
@testable import WorkspaceKit
import XCTest

extension WorkspaceAnchoredFileSystemTests {
    func testAuthorityCaptureStaysOnOpenedRootWhenSelectedSymlinkRetargets() throws {
        let fixture = try makeAuthorityCaptureFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        try FileManager.default.createSymbolicLink(
            at: fixture.selected,
            withDestinationURL: fixture.rootA
        )
        let mutation = SynchronousMutation {
            try FileManager.default.removeItem(at: fixture.selected)
            try FileManager.default.createSymbolicLink(
                at: fixture.selected,
                withDestinationURL: fixture.rootB
            )
        }

        let authority = try WorkspaceFileSystemRootAuthority(
            rootURL: fixture.selected,
            hooks: .init(eventHandler: { event in
                if event == .selectedRootOpened { mutation.run() }
            })
        )

        try mutation.rethrowIfFailed()
        XCTAssertEqual(try authorityText(authority), "root A")
        XCTAssertEqual(
            fixture.selected.resolvingSymlinksInPath().lastPathComponent,
            fixture.rootB.lastPathComponent
        )
    }

    func testAuthorityCaptureTracksOpenedDirectoryMove() throws {
        let fixture = try makeAuthorityCaptureFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let moved = fixture.parent.appendingPathComponent("moved-A", isDirectory: true)
        let mutation = SynchronousMutation {
            try FileManager.default.moveItem(at: fixture.rootA, to: moved)
        }

        let authority = try WorkspaceFileSystemRootAuthority(
            rootURL: fixture.rootA,
            hooks: .init(eventHandler: { event in
                if event == .identitySampled { mutation.run() }
            })
        )

        try mutation.rethrowIfFailed()
        XCTAssertEqual(authority.canonicalRootURL.lastPathComponent, moved.lastPathComponent)
        XCTAssertEqual(try authorityText(authority), "root A")
    }

    func testAuthorityCaptureNeverBindsReplacementInstalledBeforeIdentitySampling() throws {
        let fixture = try makeAuthorityCaptureFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let moved = fixture.parent.appendingPathComponent("opened-A", isDirectory: true)
        let mutation = SynchronousMutation {
            try FileManager.default.moveItem(at: fixture.rootA, to: moved)
            try FileManager.default.createDirectory(
                at: fixture.rootA,
                withIntermediateDirectories: true
            )
            try "replacement".write(
                to: fixture.rootA.appendingPathComponent("post.md"),
                atomically: true,
                encoding: .utf8
            )
        }

        let authority = try WorkspaceFileSystemRootAuthority(
            rootURL: fixture.rootA,
            hooks: .init(eventHandler: { event in
                if event == .selectedRootOpened { mutation.run() }
            })
        )

        try mutation.rethrowIfFailed()
        XCTAssertEqual(try authorityText(authority), "root A")
        XCTAssertEqual(
            try String(
                contentsOf: fixture.rootA.appendingPathComponent("post.md"),
                encoding: .utf8
            ),
            "replacement"
        )
    }

    func testAuthorityCaptureRejectsReplacementAfterCanonicalPathDerivation() throws {
        let fixture = try makeAuthorityCaptureFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let moved = fixture.parent.appendingPathComponent("derived-A", isDirectory: true)
        let mutation = SynchronousMutation {
            try FileManager.default.moveItem(at: fixture.rootA, to: moved)
            try FileManager.default.createDirectory(
                at: fixture.rootA,
                withIntermediateDirectories: true
            )
        }

        XCTAssertThrowsError(
            try WorkspaceFileSystemRootAuthority(
                rootURL: fixture.rootA,
                hooks: .init(eventHandler: { event in
                    if event == .canonicalPathDerived { mutation.run() }
                })
            )
        ) { error in
            XCTAssertEqual(error as? WorkspaceAnchoredFileSystemError, .namespaceChanged)
        }
        try mutation.rethrowIfFailed()
    }

    func testValidateCanonicalBindingNormalizesMovedRootWithoutReplacementToNamespaceChanged() throws {
        let fixture = try makeAuthorityCaptureFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: fixture.rootA)
        let moved = fixture.parent.appendingPathComponent("moved-away-A", isDirectory: true)
        try FileManager.default.moveItem(at: fixture.rootA, to: moved)

        XCTAssertThrowsError(try authority.validateCanonicalBinding()) { error in
            XCTAssertEqual(error as? WorkspaceAnchoredFileSystemError, .namespaceChanged)
        }
    }

    func testValidateCanonicalBindingNormalizesSymlinkReplacementToNamespaceChanged() throws {
        let fixture = try makeAuthorityCaptureFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: fixture.rootA)
        try FileManager.default.removeItem(at: fixture.rootA)
        try FileManager.default.createSymbolicLink(
            at: fixture.rootA,
            withDestinationURL: fixture.rootB
        )

        XCTAssertThrowsError(try authority.validateCanonicalBinding()) { error in
            XCTAssertEqual(error as? WorkspaceAnchoredFileSystemError, .namespaceChanged)
        }
    }

    func testValidateCanonicalBindingNormalizesDirectoryReplacementToNamespaceChanged() throws {
        let fixture = try makeAuthorityCaptureFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: fixture.rootA)
        let moved = fixture.parent.appendingPathComponent("original-A", isDirectory: true)
        try FileManager.default.moveItem(at: fixture.rootA, to: moved)
        try FileManager.default.createDirectory(
            at: fixture.rootA,
            withIntermediateDirectories: true
        )
        try "replacement root".write(
            to: fixture.rootA.appendingPathComponent("post.md"),
            atomically: true,
            encoding: .utf8
        )

        XCTAssertThrowsError(try authority.validateCanonicalBinding()) { error in
            XCTAssertEqual(error as? WorkspaceAnchoredFileSystemError, .namespaceChanged)
        }
    }

    /// The descriptor of a file with hard links reports whichever name any process looked up last.
    func testCanonicalizedLocationKeepsTheRequestedNameOfAHardLinkedFile() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("Posts/a.md")
        let otherName = root.appendingPathComponent("Posts/b.md").path
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try "text".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.linkItem(atPath: file.path, toPath: otherName)
        for (name, target) in [
            "relative.md": "Posts/a.md", "absolute.md": file.path, "chain.md": "folder/../relative.md",
            "folder": "Posts",
        ] {
            try FileManager.default.createSymbolicLink(
                atPath: root.appendingPathComponent(name).path, withDestinationPath: target
            )
        }
        var requests = ["Posts/a.md", "relative.md", "absolute.md", "chain.md", "folder/a.md"]
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("posts/A.MD").path) {
            requests.append("posts/A.MD")
        }

        let isFinished = OSAllocatedUnfairLock(initialState: false)
        defer { isFinished.withLock { $0 = true } }
        DispatchQueue.global().async {
            while !isFinished.withLock({ $0 }) {
                Darwin.close(Darwin.open(otherName, O_RDONLY))
            }
        }
        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        for request in requests {
            let answers = try (0 ..< 200).map { _ in
                try authority.canonicalizedLocation(relativePath: request).relativePath
            }
            XCTAssertEqual(Set(answers), ["Posts/a.md"], request)
        }
    }

    /// The system opens a file through at most `MAXSYMLINKS` symlinks.
    func testCanonicalizedLocationFollowsTheLongestSymlinkChainThatOpens() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("a.md").path
        try "text".write(toFile: file, atomically: true, encoding: .utf8)
        try FileManager.default.linkItem(atPath: file, toPath: root.appendingPathComponent("b.md").path)
        var target = "a.md"
        for index in 1 ... MAXSYMLINKS {
            let name = "link-\(index).md"
            try FileManager.default.createSymbolicLink(
                atPath: root.appendingPathComponent(name).path, withDestinationPath: target
            )
            target = name
        }

        let authority = try WorkspaceFileSystemRootAuthority(rootURL: root)
        XCTAssertEqual(try authority.canonicalizedLocation(relativePath: target).relativePath, "a.md")
    }

    func testAsyncAuthorityCaptureHonorsCancellationBeforeReturningLiveAuthority() async throws {
        let fixture = try makeAuthorityCaptureFixture()
        defer { try? FileManager.default.removeItem(at: fixture.parent) }
        let gate = CaptureCancellationGate()

        let task = Task {
            try await WorkspaceFileSystemRootAuthority.withCapturedRoot(
                rootURL: fixture.rootA,
                hooks: .init(eventHandler: { event in
                    if event == .selectedRootOpened {
                        gate.markOpened()
                        gate.waitForContinue()
                    }
                })
            ) { $0 }
        }

        await gate.waitUntilOpened()
        task.cancel()
        gate.allowContinue()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation to reject a live authority")
        } catch is CancellationError {
            // Expected: cancellation wins over a successfully opened descriptor.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testCancellationDuringCapturedWorkUsesTheAsyncCancellationError() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            try await WorkspaceFileSystemRootAuthority.withCapturedRoot(rootURL: root) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                try WorkspaceAnchoredFileSystem.checkCancellation()
            }
            XCTFail("Expected cancellation during the filesystem operation")
        } catch is CancellationError {
            // The filesystem cancellation is reported through the scan's async API.
        }
    }

    private struct AuthorityCaptureFixture {
        let parent: URL
        let rootA: URL
        let rootB: URL
        let selected: URL
    }

    private func makeAuthorityCaptureFixture() throws -> AuthorityCaptureFixture {
        let parent = try makeTemporaryDirectory()
        let rootA = parent.appendingPathComponent("A", isDirectory: true)
        let rootB = parent.appendingPathComponent("B", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
        try "root A".write(
            to: rootA.appendingPathComponent("post.md"),
            atomically: true,
            encoding: .utf8
        )
        try "root B".write(
            to: rootB.appendingPathComponent("post.md"),
            atomically: true,
            encoding: .utf8
        )
        return AuthorityCaptureFixture(
            parent: parent,
            rootA: rootA,
            rootB: rootB,
            selected: parent.appendingPathComponent("selected", isDirectory: true)
        )
    }

    private func authorityText(_ authority: WorkspaceFileSystemRootAuthority) throws -> String {
        let location = try authority.location(relativePath: "post.md")
        let result = try WorkspaceAnchoredFileSystem.read(
            location,
            maximumByteCount: nil
        )
        return try XCTUnwrap(String(data: result.data, encoding: .utf8))
    }
}

/// Deterministic cancellation gate for authority capture tests — condition waits only, no
/// timing sleeps.
private final class CaptureCancellationGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var opened = false
    private var shouldContinue = false

    func markOpened() {
        condition.lock()
        opened = true
        condition.broadcast()
        condition.unlock()
    }

    func waitUntilOpened() async {
        await withCheckedContinuation { continuation in
            // Condition wait only (no timing sleep). Safe if opened already flipped.
            Thread.detachNewThread {
                self.condition.lock()
                while !self.opened {
                    self.condition.wait()
                }
                self.condition.unlock()
                continuation.resume()
            }
        }
    }

    func waitForContinue() {
        condition.lock()
        while !shouldContinue {
            condition.wait()
        }
        condition.unlock()
    }

    func allowContinue() {
        condition.lock()
        shouldContinue = true
        condition.broadcast()
        condition.unlock()
    }
}
