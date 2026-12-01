import Darwin
import Foundation
@testable import WorkspaceKit
import XCTest

/// Owner decision 2026-11-29: a volume root on another device than the app-private root is
/// refused before Foundation is asked for an item-replacement directory, because Foundation's
/// directory for that volume lies in `<root>/.TemporaryItems/folders.<uid>/`.
extension ExportArtifactWriterTests {
    func testVolumeRootIsRefusedBeforeFoundationIsAskedAndGainsNoEntry() throws {
        for replaces in [false, true] {
            let fixture = try makeExportFixture(originalText: replaces ? "original" : nil)
            let before = try entries(in: fixture.directory)
            let chosenFolder = fixture.directory.path(percentEncoded: false)
            let probe = ExportBoundaryProbe(watchedDirectory: chosenFolder)
            let disposition: ExportArtifactDisposition = try replaces
                ? .replaceConfirmed(identity(at: fixture.destination))
                : .createNew
            let outcome = export(
                to: fixture.destination,
                disposition: disposition,
                probe: probe,
                hooks: probe.hooks(
                    stagingDirectory: { _ in
                        XCTFail("Foundation must not be asked for a volume-root destination")
                        throw CocoaError(.fileWriteNoPermission)
                    },
                    volumeRoot: { url in
                        WorkspaceRootContainment.normalizedDirectoryPath(url.path(percentEncoded: false))
                            == WorkspaceRootContainment.normalizedDirectoryPath(chosenFolder)
                    }
                )
            )
            XCTAssertEqual(outcome, .notCommitted(.volumeRootDestination), "replaces: \(replaces)")
            XCTAssertEqual(try entries(in: fixture.directory), before)
            if replaces {
                XCTAssertEqual(try text(at: fixture.destination), "original")
            } else {
                XCTAssertFalse(exists(fixture.destinationPath))
            }
            XCTAssertFalse(probe.createdStaging)
            XCTAssertTrue(probe.calls(at: .inspectFoundationScaffolding).allSatisfy { $0.operation == .fstatat })
            XCTAssertTrue(probe.calls(at: .inspectStagingDirectory).isEmpty)
            XCTAssertFalse(probe.calls.contains { $0.operation == .open && $0.path == chosenFolder })
        }
    }

    /// A private root that cannot be shown to share the chosen root's device is no reason to ask
    /// Foundation: a missing root and a file in its place are refused like no root at all.
    func testVolumeRootWithAnUnprovablePrivateRootIsRefused() throws {
        let fixture = try makeExportFixture()
        let fileRoot = fixture.base.appendingPathComponent("file-root")
        try Data().write(to: fileRoot)
        for root in [fixture.base.appendingPathComponent("missing-root", isDirectory: true), fileRoot] {
            let probe = ExportBoundaryProbe()
            let outcome = export(
                to: fixture.destination,
                disposition: .createNew,
                probe: probe,
                hooks: probe.hooks(volumeRoot: { _ in true }),
                appPrivateRoot: root
            )
            XCTAssertEqual(outcome, .notCommitted(.volumeRootDestination), root.lastPathComponent)
            XCTAssertFalse(probe.createdStaging)
            XCTAssertEqual(probe.calls(at: .inspectPrivateRoot).map(\.operation), [.fstatat])
        }
    }

    /// A volume root on the private root's device keeps the existing path: Foundation stages under
    /// the private root (rule (b)) and the export commits.
    func testVolumeRootSharingThePrivateRootDeviceStillStages() throws {
        let fixture = try makeExportFixture()
        let sandbox = try makeFakeSandbox(fixture)
        let destination = sandbox.home.appendingPathComponent("export.html", isDirectory: false)
        let probe = ExportBoundaryProbe()
        let outcome = export(
            "volume root export",
            to: destination,
            disposition: .createNew,
            probe: probe,
            hooks: probe.hooks(stagingDirectory: sandbox.provider, volumeRoot: { _ in true }),
            appPrivateRoot: sandbox.privateRoot
        )
        XCTAssertNotNil(requireCommitted(outcome))
        XCTAssertEqual(try text(at: destination), "volume root export")
        XCTAssertEqual(try entries(in: sandbox.temporaryItems), [])
    }

    /// An unreadable answer (`nil`) and an ordinary folder (`false`) both leave the decision to
    /// the checks after Foundation's answer.
    func testUnknownOrNonRootFolderStillAsksFoundation() throws {
        for answer: Bool? in [nil, false] {
            let fixture = try makeExportFixture()
            let probe = ExportBoundaryProbe()
            let outcome = export(
                "ordinary \(String(describing: answer))",
                to: fixture.destination,
                disposition: .createNew,
                probe: probe,
                hooks: probe.hooks(volumeRoot: { _ in answer })
            )
            XCTAssertNotNil(requireCommitted(outcome), "answer: \(String(describing: answer))")
            XCTAssertTrue(probe.createdStaging)
        }
    }

    /// Opt-in (`PLAINSONG_RUN_EXPORT_DISK_IMAGE_PROBE=1`): a real APFS disk image mounted below
    /// the test's temporary folder, with the private root on the boot volume as in the sandbox.
    /// Its root is refused and gains no `.TemporaryItems`; a folder on it still commits through
    /// Foundation's staging directory at the volume root.
    func testRealDiskImageRootIsRefusedAndItsSubfolderCommits() throws {
        guard ProcessInfo.processInfo.environment["PLAINSONG_RUN_EXPORT_DISK_IMAGE_PROBE"] == "1" else {
            throw XCTSkip("Set PLAINSONG_RUN_EXPORT_DISK_IMAGE_PROBE=1 to mount a disk image.")
        }
        let fixture = try makeExportFixture()
        let image = fixture.base.appendingPathComponent("volume.dmg").path(percentEncoded: false)
        let mountPoint = fixture.base.appendingPathComponent("mount", isDirectory: true)
        let mountPath = mountPoint.path(percentEncoded: false)
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
        try Self.hdiutil(["create", "-quiet", "-size", "32m", "-fs", "APFS", "-volname", "PlainsongExportProbe", image])
        try Self.hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", mountPath, image])
        addTeardownBlock {
            try? Self.hdiutil(["detach", "-quiet", "-force", mountPath])
        }
        let subfolder = mountPoint.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
        // `fseventsd` may create its folder at any moment; it is not the writer's.
        let rootEntries = { try self.entries(in: mountPoint).filter { $0 != ".fseventsd" } }
        let rootBefore = try rootEntries()

        let rootOutcome = export(
            to: mountPoint.appendingPathComponent("probe.html", isDirectory: false),
            disposition: .createNew,
            appPrivateRoot: fixture.base
        )
        XCTAssertEqual(rootOutcome, .notCommitted(.volumeRootDestination))
        XCTAssertEqual(try rootEntries(), rootBefore)
        XCTAssertEqual(rootBefore, ["sub"])

        let subfolderDestination = subfolder.appendingPathComponent("probe.html", isDirectory: false)
        let subfolderOutcome = export(
            "disk image subfolder",
            to: subfolderDestination,
            disposition: .createNew,
            appPrivateRoot: fixture.base
        )
        XCTAssertNotNil(requireCommitted(subfolderOutcome))
        XCTAssertEqual(try text(at: subfolderDestination), "disk image subfolder")
        XCTAssertEqual(try entries(in: subfolder), ["probe.html"])
    }

    private static func hdiutil(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw POSIXError(.EIO)
        }
    }
}
