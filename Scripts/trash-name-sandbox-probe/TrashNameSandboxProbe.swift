import AppKit
import Darwin
import Foundation
import WorkspaceKit

/// Receives one workspace folder through LaunchServices (the folder grant the App gets from
/// the Open panel), then moves a file and a folder to the real Trash through the production
/// WorkspaceKit staging and recycler. Each item must reach `~/.Trash` under its own name,
/// pass the exact-identity proof, and leave no `.plainsong-trash-*` staging in the workspace.
final class ProbeDelegate: NSObject, NSApplicationDelegate {
    private var handled = false

    func applicationDidFinishLaunching(_: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [self] in
            guard !handled else { return }
            finish(false, "no folder was delivered by LaunchServices")
        }
    }

    func application(_: NSApplication, open urls: [URL]) {
        guard !handled, let url = urls.first else { return }
        handled = true
        Task { @MainActor in
            do {
                try await run(url)
                finish(true, "file and folder reached the Trash under their own names")
            } catch {
                finish(false, "\(error)")
            }
        }
    }

    private func run(_ folderURL: URL) async throws {
        print("APP_SANDBOX_CONTAINER_ID=\(ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] ?? "nil")")
        print("workspace=\(folderURL.path(percentEncoded: false))")
        let rootAuthority = try WorkspaceFileSystemRootAuthority(
            rootURL: folderURL,
            securityScopedURL: folderURL
        )
        let names = try String(
            contentsOf: folderURL.appendingPathComponent("probe-names.txt"),
            encoding: .utf8
        ).split(separator: "\n").map(String.init)
        for name in names {
            try await trash(rootAuthority.location(relativePath: "notes/\(name)"))
        }
        let staging = try FileManager.default.contentsOfDirectory(
            atPath: folderURL.path(percentEncoded: false)
        ).filter { $0.hasPrefix(".plainsong-trash-") }
        guard staging.isEmpty else {
            throw ProbeFailure("staging left in the workspace: \(staging)")
        }
    }

    private func trash(_ source: WorkspaceFileSystemLocation) async throws {
        let leaf = source.fileURL.lastPathComponent
        let expectation = try WorkspaceNoFollowItemInspector.inspect(at: source)
        let operations = WorkspaceFileOperations()
        let sourceParentExpectation = try WorkspaceNoFollowItemInspector.inspectParent(of: source)
        let plan = try operations.makeTrashStagingPlan(for: source)
        print("\(leaf): staged=\(plan.stagingLocation.relativePath)")
        let outcome = await operations.trash(
            source,
            expecting: expectation,
            sourceParentExpectation: sourceParentExpectation,
            stagingPlan: plan
        )
        guard case let .trashed(result) = outcome else {
            throw ProbeFailure("\(leaf) was not proven trashed: \(outcome)")
        }
        let trashURL = result.trashURL
        print("\(leaf): trash=\(trashURL.path(percentEncoded: false)) cleanup=\(result.stagingCleanupState)")
        guard trashURL.lastPathComponent == leaf else {
            throw ProbeFailure("\(leaf) reached the Trash as \(trashURL.lastPathComponent)")
        }
        guard trashURL.deletingLastPathComponent().standardizedFileURL.path
            == userTrashPath()
        else {
            throw ProbeFailure("\(leaf) reached \(trashURL.path), not the user's Trash")
        }
        guard result.stagingCleanupState == .removed else {
            throw ProbeFailure("\(leaf) left staging: \(result.stagingCleanupState)")
        }
        // The App's committed-Trash proof: exact spelling and identity in a Trash that
        // refuses listing (docs/decisions/2026-12-02-trash-proof-without-listing.md).
        let reported = try WorkspaceFileSystemLocation(fileURL: trashURL)
        guard try WorkspaceNoFollowItemInspector.inspectExact(at: reported) == expectation else {
            throw ProbeFailure("\(leaf) in the Trash is not the expected item")
        }
        print("\(leaf): exact Trash entry proven")
    }

    private func userTrashPath() -> String {
        guard let entry = getpwuid(getuid()), let home = entry.pointee.pw_dir else { return "" }
        return URL(fileURLWithPath: String(cString: home))
            .appendingPathComponent(".Trash", isDirectory: true)
            .standardizedFileURL.path
    }

    private func finish(_ passed: Bool, _ message: String) {
        print(passed ? "PASS: \(message)" : "FAIL: \(message)")
        fflush(stdout)
        exit(passed ? 0 : 1)
    }
}

struct ProbeFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}

@main
enum TrashNameSandboxProbe {
    static func main() {
        let application = NSApplication.shared
        let delegate = ProbeDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.prohibited)
        application.run()
    }
}
