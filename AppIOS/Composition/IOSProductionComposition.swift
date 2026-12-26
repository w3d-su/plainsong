import EditorKitIOS
import Foundation
import PreviewKit
import PreviewKitContracts
import SyntaxKit
import UIKit
import WorkspaceCore
import WorkspaceKitIOS

/// C0 remains an unavailable sentinel for contract regressions. The production
/// factory composes the existing providers after the recorded M0 admission.
@MainActor
struct IOSProductionComposition {
    static var c0: IOSProductionComposition {
        IOSProductionComposition()
    }

    let capabilities = IOSSceneCapabilities(
        editor: nil,
        documents: nil,
        workspace: nil,
        preview: nil,
        assets: nil
    )
    let unavailableMessage = "Development scaffold. Editing and file access await device validation and providers."

    /// Folder search reads one document under the scene's current directory grant,
    /// holding its lease for the read. Size and encoding match opening the file: at most
    /// 512 KB, and UTF-8 that round-trips to the same bytes (a BOM is refused).
    static func readSearchDocument(
        _ location: IOSFileLocation,
        controller: IOSDocumentSceneController,
        access: IOSWorkspaceAccessService
    ) async throws -> String {
        guard controller.grantIsCurrent, let grant = controller.currentGrant,
              grant.scope == .directory,
              location.workspaceID == grant.workspaceID,
              location.accessGeneration == grant.accessGeneration
        else { throw IOSWorkspaceFailure.grantChanged }
        let lease = try access.acquireLease(for: grant)
        defer { lease.release() }
        return try await readSearchDocument(location, grant: grant, lease: lease, access: access)
    }

    nonisolated static func readSearchDocument(
        _ location: IOSFileLocation,
        grant: IOSWorkspaceGrant,
        lease: any IOSWorkspaceAccessLease,
        access: IOSWorkspaceAccessService
    ) async throws -> String {
        guard location.workspaceID == grant.workspaceID,
              location.accessGeneration == grant.accessGeneration
        else { throw IOSWorkspaceFailure.grantChanged }
        let payload: Data
        do {
            payload = try await access.read(
                location,
                lease: lease,
                operationID: UUID(),
                maximumByteCount: IOSWorkspaceSearchLimits.maximumFileBytes
            ).data
        } catch let failure as IOSWorkspaceFailure where failure == .tooLarge {
            throw IOSWorkspaceSearchReadError.tooLarge
        }
        let decoded = await Task.detached(priority: .userInitiated) {
            IOSDocumentTextCodec.decode(payload)
        }.value
        guard let decoded else {
            throw IOSWorkspaceSearchReadError.unsupportedEncoding
        }
        return decoded
    }

    /// Acquires one lease for an entire folder-search pass and reads + decodes off-main.
    static func beginSearchSession(
        controller: IOSDocumentSceneController,
        access: IOSWorkspaceAccessService
    ) throws -> IOSWorkspaceSearchSession {
        guard controller.grantIsCurrent, let grant = controller.currentGrant, grant.scope == .directory else {
            throw IOSWorkspaceFailure.grantChanged
        }
        let lease = try access.acquireLease(for: grant)
        return IOSWorkspaceSearchSession(
            read: { location in
                try await readSearchDocument(location, grant: grant, lease: lease, access: access)
            },
            finish: {
                lease.release()
            }
        )
    }

    /// The real providers share one access service and one UIDocument-backed store.
    /// M0 owner prerequisites and candidate readiness are recorded in the ledger.
    static func makeProduction(recoveryDirectory: URL? = nil) throws -> IOSProductionRuntime {
        let access = IOSWorkspaceAccessFactory.makeProduction()
        let recovery = try recoveryDirectory ?? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        ).appendingPathComponent("Plainsong/Recovery", isDirectory: true)
        let documents = IOSUIDocumentStore(coordinatedAccess: access, recoveryDirectory: recovery)
        let editor = try IOSSourceEditorController(syntaxTokenizer: MarkdownSyntaxTokenizer())
        let preview = PreviewController()
        preview.installAssetReader(access)
        let controller = IOSDocumentSceneController(
            documents: documents, workspace: access, editor: editor, preview: preview,
            assets: access, admission: .process,
            assetContext: { [weak access] in access?.previewContext(for: $0) },
            openDestinationFolder: { try await access.openDestinationFolder(selectedURL: $0) }
        )
        // PreviewController already opens HTTP(S) through PreviewPlatform.
        // Its event is informational here; a second scene opener duplicates it.
        let recoveryUI = IOSRecoveryController(
            list: { await documents.recoveryList() },
            load: { try await documents.loadRecovery(recordID: $0) },
            capture: { try controller.captureRecoveryRestore($0) },
            restore: { capture, folder, isCurrent in
                try await controller.restoreRecovery(
                    capture, in: folder,
                    loadRecord: { try await documents.loadRecovery(recordID: $0) }, isCurrent: isCurrent
                )
            },
            discard: { record in
                try await documents.discardRecovery(
                    recordID: record.recordID,
                    persistedText: record.source,
                    liveText: record.source,
                    liveVersion: record.revisionVersion
                )
            }
        )
        let readWorkspaceDocument: @MainActor (IOSFileLocation) async throws -> String = { [
            weak controller,
            weak access
        ] location in
            guard let controller, let access else { throw IOSWorkspaceFailure.grantChanged }
            return try await readSearchDocument(location, controller: controller, access: access)
        }
        let runtime = try IOSProductionRuntime(
            controller: controller, editor: editor, preview: preview,
            currentGrant: { [weak controller] in
                guard controller?.grantIsCurrent == true else { return nil }
                return controller?.currentGrant
            },
            refreshWorkspace: { [weak controller] in
                guard let controller else { throw IOSDocumentFailure.unavailable }
                try await controller.refreshWorkspace()
            },
            openPickedURL: { [weak controller] url, scope in
                guard let controller else { throw IOSDocumentFailure.unavailable }
                try await controller.openPickedURL(url, scope: scope)
            },
            shutdown: { [controller] in await controller.shutdown() }, recovery: recoveryUI,
            conflictCopy: IOSConflictCopyCoordinator(controller: controller),
            readWorkspaceDocument: readWorkspaceDocument
        )
        runtime.scene.surfaces.beginWorkspaceSearchSession = { [weak controller, weak access] in
            guard let controller, let access else { throw IOSWorkspaceFailure.grantChanged }
            return try beginSearchSession(controller: controller, access: access)
        }
        runtime.scene.surfaces.reviewCloudVersions = { [weak controller, weak runtime] id in
            guard let controller else { throw IOSDocumentFailure.unavailable }
            runtime?.beginCloudVersionReview()
            return try await controller.reviewVersions(id)
        }
        runtime.scene.surfaces.cloudVersionReviewEnded = { [weak runtime] in runtime?.endCloudVersionReview() }
        runtime.scene.surfaces.applyCloudVersion = { [weak controller, weak scene = runtime.scene] id, review in
            guard let controller else { throw IOSDocumentFailure.unavailable }
            do {
                try await controller.chooseVersion(id, from: review)
            } catch is IOSCloudVersionReopenFailure {
                scene?.presentedError = IOSShellError(
                    title: "Version Saved",
                    message: "Open the document again in Files to continue editing the chosen version. Your earlier text is in Recovered Drafts."
                )
            }
        }
        runtime.recentPresentation.install(
            access: access,
            openRecent: { [weak controller] recordID in
                guard let controller else { throw IOSDocumentFailure.unavailable }
                try await controller.openRecent(recordID: recordID, using: access)
            },
            reselectionScope: { [weak controller] in controller?.currentGrant?.scope ?? .singleFile }
        )
        recoveryUI.onRestored = { [weak scene = runtime.scene] in scene?.navigateToDocument() }
        recoveryUI.onPresent = { [weak runtime] in runtime?.prepareForReadOnlyPresentation() }
        recoveryUI.onDismissed = { [weak runtime] in runtime?.restoreCommandFocusAfterReadOnlyPresentation() }
        runtime.conflictCopy?.onIdle = { [weak runtime] in runtime?.restoreCommandFocusAfterReadOnlyPresentation() }
        controller.onPreviewDocumentOpened = { [weak scene = runtime.scene] in scene?.navigateToDocument() }
        controller.onNavigationFailure = { [weak scene = runtime.scene] message in
            scene?.presentedError = IOSShellError(title: "Link Could Not Be Opened", message: message)
        }
        controller.onPreviewUnavailable = { [weak scene = runtime.scene] message in
            scene?.presentedError = IOSShellError(title: "Preview Unavailable", message: message)
        }
        return runtime
    }

    private init() {}
}
