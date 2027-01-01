import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKit
import PreviewKitContracts
import SwiftUI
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

    let capabilities = IOSSceneCapabilities(editor: nil, documents: nil, workspace: nil, preview: nil, assets: nil)
    let unavailableMessage = "Development scaffold. Editing and file access await device validation and providers."

    /// Folder search reads one document under the scene's current directory grant,
    /// holding its lease for the read. It reads at most 512 KB. The encoding rule matches
    /// opening the file: UTF-8 that round-trips to the same bytes (a BOM is refused).
    static func readSearchDocument(
        _ location: IOSFileLocation, controller: IOSDocumentSceneController, access: IOSWorkspaceAccessService
    ) async throws -> String {
        guard controller.grantIsCurrent, let grant = controller.currentGrant, grant.scope == .directory,
              location.workspaceID == grant.workspaceID, location.accessGeneration == grant.accessGeneration
        else { throw IOSWorkspaceFailure.grantChanged }
        let lease = try access.acquireLease(for: grant)
        defer { lease.release() }
        return try await readSearchDocument(location, grant: grant, lease: lease, access: access)
    }

    nonisolated static func readSearchDocument(
        _ location: IOSFileLocation, grant: IOSWorkspaceGrant,
        lease: any IOSWorkspaceAccessLease, access: IOSWorkspaceAccessService
    ) async throws -> String {
        guard location.workspaceID == grant.workspaceID, location.accessGeneration == grant.accessGeneration
        else { throw IOSWorkspaceFailure.grantChanged }
        let payload: Data
        do {
            payload = try await access.read(
                location, lease: lease, operationID: UUID(), maximumByteCount: IOSWorkspaceSearchLimits.maximumFileBytes
            ).data
        } catch let failure as IOSWorkspaceFailure where failure == .tooLarge {
            throw IOSWorkspaceSearchReadError.tooLarge
        }
        guard let decoded = await Task.detached(
            priority: .userInitiated,
            operation: { IOSDocumentTextCodec.decode(payload) }
        ).value else {
            throw IOSWorkspaceSearchReadError.unsupportedEncoding
        }
        return decoded
    }

    static func beginSearchSession(
        controller: IOSDocumentSceneController, access: IOSWorkspaceAccessService
    ) throws -> IOSWorkspaceSearchSession {
        guard controller.grantIsCurrent, let grant = controller.currentGrant, grant.scope == .directory else {
            throw IOSWorkspaceFailure.grantChanged
        }
        let lease = try access.acquireLease(for: grant)
        return IOSWorkspaceSearchSession(
            read: { try await readSearchDocument($0, grant: grant, lease: lease, access: access) },
            finish: { lease.release() }
        )
    }

    /// The real providers share one access service and one UIDocument-backed store.
    /// M0 owner prerequisites and candidate readiness are recorded in the ledger.
    static func makeProduction(recoveryDirectory: URL? = nil) throws -> IOSProductionRuntime {
        let access = IOSWorkspaceAccessFactory.makeProduction()
        let recovery = try recoveryDirectory ?? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("Plainsong/Recovery", isDirectory: true)
        let documents = IOSUIDocumentStore(coordinatedAccess: access, recoveryDirectory: recovery)
        let editor = try IOSSourceEditorController(syntaxTokenizer: MarkdownSyntaxTokenizer())
        let preview = PreviewController(
            loadImmediately: false, persistentWebsiteData: false
        )
        preview.installAssetReader(access)
        let controller = IOSDocumentSceneController(
            documents: documents, workspace: access, editor: editor, preview: preview, assets: access,
            admission: .process, assetContext: { [weak access] in access?.previewContext(for: $0) },
            openDestinationFolder: { try await access.openDestinationFolder(selectedURL: $0) }
        )
        let recoveryUI = makeRecoveryController(documents: documents, controller: controller)
        let runtime = try IOSProductionRuntime(
            controller: controller, editor: editor, preview: preview,
            currentGrant: { [weak controller] in controller?.grantIsCurrent == true ? controller?.currentGrant : nil },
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
            readWorkspaceDocument: { [weak controller, weak access] location in
                guard let controller, let access else { throw IOSWorkspaceFailure.grantChanged }
                return try await readSearchDocument(location, controller: controller, access: access)
            }
        )
        wireSurfaces(runtime: runtime, controller: controller, access: access, recoveryUI: recoveryUI)
        return runtime
    }

    private static func makeRecoveryController(
        documents: IOSUIDocumentStore, controller: IOSDocumentSceneController
    ) -> IOSRecoveryController {
        IOSRecoveryController(
            list: { await documents.recoveryList() },
            load: { try await documents.loadRecovery(recordID: $0) },
            capture: { try controller.captureRecoveryRestore($0) },
            restore: { capture, folder, isCurrent in
                try await controller.restoreRecovery(
                    capture, in: folder,
                    loadRecord: { try await documents.loadRecovery(recordID: $0) },
                    isCurrent: isCurrent
                )
            }
        )
    }

    private static func wireSurfaces(
        runtime: IOSProductionRuntime, controller: IOSDocumentSceneController,
        access: IOSWorkspaceAccessService, recoveryUI: IOSRecoveryController
    ) {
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
                    message: "Open the document again in Files to continue editing the chosen version. " +
                        "Your earlier text is in Recovered Drafts."
                )
            }
        }
        runtime.recentPresentation.install(
            access: access,
            openRecent: { [weak controller] id in
                guard let controller else { throw IOSDocumentFailure.unavailable }
                try await controller.openRecent(recordID: id, using: access)
            },
            reselectionScope: { [weak controller] in controller?.currentGrant?.scope ?? .singleFile }
        )
        recoveryUI.onRestored = { [weak scene = runtime.scene] in scene?.navigateToDocument() }
        recoveryUI.onPresent = { [weak runtime] in runtime?.prepareForReadOnlyPresentation() }
        recoveryUI.onDismissed = { [weak runtime] in runtime?.restoreCommandFocusAfterReadOnlyPresentation() }
        runtime.conflictCopy?.onIdle = { [weak runtime] in runtime?.restoreCommandFocusAfterReadOnlyPresentation() }
        controller.onPreviewDocumentOpened = { [weak scene = runtime.scene] in scene?.navigateToDocument() }
        controller.canClaimPreviewFocus = { [weak runtime] in runtime?.canClaimPreviewFocus == true }
        controller.onNavigationFailure = { [weak scene = runtime.scene] in
            scene?.presentedError = IOSShellError(title: "Link Could Not Be Opened", message: $0)
        }
        controller.onPreviewUnavailable = { [weak scene = runtime.scene] in
            scene?.presentedError = IOSShellError(title: "Preview Unavailable", message: $0)
        }
    }

    private init() {}
}

extension IOSProductionRuntime {
    func apply(_ preferences: IOSAppPreferences, colorScheme: ColorScheme) {
        previewThemeName = preferences.previewAppearance.rawValue
        systemAppearanceIsDark = colorScheme == .dark
        // System follows the environment. Light and dark force the editor's
        // traits so dynamic system colors cannot inherit the opposite appearance.
        let interfaceStyle: UIUserInterfaceStyle
        let themeStyle: UIUserInterfaceStyle
        switch preferences.editorAppearance {
        case .system:
            interfaceStyle = .unspecified
            themeStyle = colorScheme == .dark ? .dark : .light
        case .light:
            interfaceStyle = .light
            themeStyle = .light
        case .dark:
            interfaceStyle = .dark
            themeStyle = .dark
        }
        editor.applyInterfaceStyle(interfaceStyle)
        let theme = IOSEditorTheme.reading(
            appearance: themeStyle, pointSize: CGFloat(preferences.editorFontSize),
            fontName: preferences.editorFontName, palette: preferences.editorPalette
        )
        if editor.theme != theme { editor.theme = theme }
        if editor.showsLineNumbers != preferences.showsLineNumbers {
            editor.showsLineNumbers = preferences.showsLineNumbers
        }
        typewriterRequested = preferences.typewriterSyncEnabled
        applyTypewriter(layout: scene.layout)
        preview.setTheme(preferences.previewAppearance.rawValue)
        preview.setAllowsRemoteImages(preferences.allowsRemoteImages)
        if let sceneController = controller as? IOSDocumentSceneController {
            sceneController.preferredNewDocumentExtension = preferences.newFileExtension.rawValue
            if let store = sceneController.documents as? IOSUIDocumentStore {
                store.timing = IOSDocumentTiming(
                    autosaveDelayNanoseconds: preferences.autosaveDelayNanoseconds,
                    backgroundFlushNanoseconds: store.timing.backgroundFlushNanoseconds
                )
            }
            if let access = sceneController.workspace as? IOSWorkspaceAccessService {
                access.setAssetDirectoryName(preferences.assetDirectoryName)
            }
        }
    }

    func beginExport(_ kind: IOSDocumentExportKind) {
        guard !exporter.isRunning else { return }
        guard let stored = controller.snapshot.document else {
            scene.presentedError = IOSShellError(title: "Couldn't Export", message: "Open a document before exporting.")
            return
        }
        let editorSnap = editor.captureSnapshot()
        let document = (editorSnap?.revision.documentID == stored.revision.documentID ? editorSnap?.document : nil) ??
            stored.document
        let sceneController = controller as? IOSDocumentSceneController
        let assetAccess: PreviewAssetAccessContext? = sceneController.flatMap { ctrl in
            guard ctrl.grantIsCurrent, let grant = ctrl.currentGrant, grant.scope == .directory else { return nil }
            return ctrl.assetContext(grant)
        }
        let documentID = stored.revision.documentID
        exporter.onFailure = { [weak scene] in
            scene?.presentedError = IOSShellError(title: "Couldn't Export", message: $0)
        }
        exporter.onNote = { [weak scene] in
            scene?.presentedError = IOSShellError(title: "Exported with Changes", message: $0)
        }
        exporter.begin(
            kind,
            source: DocumentTextChange(
                text: document.text, version: document.version,
                fileKind: document.fileKind, fileURL: stored.location.fileURL
            ),
            assetAccess: assetAccess,
            theme: IOSExportTheme.resolve(
                kind: kind, preference: previewThemeName, systemIsDark: systemAppearanceIsDark
            ),
            assetReader: sceneController?.workspace as? IOSWorkspaceAccessService,
            isCurrent: { [weak self] in self?.controller.snapshot.document?.revision.documentID == documentID }
        )
    }

    /// The installed document as the performance probe sees it. Nil with no document.
    func performanceProbeTarget() -> IOSPerformanceProbeTarget? {
        guard let snapshot = editor.captureSnapshot() else { return nil }
        let editor = editor
        let preview = preview
        return IOSPerformanceProbeTarget(
            textView: editor.textView,
            documentName: snapshot.document.fileURL?.lastPathComponent ?? "Untitled",
            fileKind: String(describing: snapshot.document.fileKind), canWrite: snapshot.canWrite,
            setHighlightObserver: { obs in editor.onHighlightApplied = obs.map { handler in { _ in handler() } } },
            setRenderObserver: { preview.renderTimingObserver = $0 },
            previewIsVisible: { preview.webView.window != nil }
        )
    }
}
