import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

final class WorkspaceEditorImageThumbnailAdapter: EditorImageThumbnailLoading {
    private let provider: any WorkspaceImageThumbnailLoading
    init(provider: any WorkspaceImageThumbnailLoading) {
        self.provider = provider
    }

    func loadThumbnail(
        rootURL: URL, documentDirectoryRelativePath: String, source: String, maxPixelSize: Int
    ) async -> EditorImageThumbnailOutcome {
        let outcome = await provider.loadThumbnail(
            rootURL: rootURL, documentDirectoryRelativePath: documentDirectoryRelativePath,
            source: source, maxPixelSize: maxPixelSize
        )
        switch outcome {
        case let .ready(thumb):
            return .ready(EditorImageThumbnail(
                pngData: thumb.pngData, pixelWidth: thumb.pixelWidth, pixelHeight: thumb.pixelHeight,
                resolvedWorkspaceRelativePath: thumb.resolvedWorkspaceRelativePath,
                contentModificationDate: thumb.contentModificationDate
            ))
        case let .stayRaw(reason): return .stayRaw(reason)
        case .failed(.missingFile): return .failed(.missingFile)
        case .failed(.unreadableFile): return .failed(.unreadableFile)
        case .failed(.decodeFailed): return .failed(.decodeFailed)
        case .failed(.emptyImage): return .failed(.emptyImage)
        }
    }
}

@MainActor
final class WorkspaceImageAssetInsertionLease {
    private let id = UUID()
    private weak var registry: AppDocumentRegistry?
    private var context: WorkspaceRootContext?

    init(appState: AppState, rootURL: URL) {
        let context = appState.workspaceRootContext
        self.context = context
        registry = appState.registry
        context.workspaceImageAssetInsertionCount += 1
        appState.registry.activeImageInsertions[id] = (RegisteredWindowState(window: appState.windowState), rootURL)
    }

    deinit {
        guard let context else { return }
        let registry = registry
        let id = id
        Task { @MainActor in
            if context.workspaceImageAssetInsertionCount > 0 { context.workspaceImageAssetInsertionCount -= 1 }
            registry?.activeImageInsertions[id] = nil
        }
    }

    func release() {
        guard let context else { return }
        self.context = nil
        if context.workspaceImageAssetInsertionCount > 0 { context.workspaceImageAssetInsertionCount -= 1 }
        registry?.activeImageInsertions[id] = nil
    }
}

@MainActor
extension AppState {
    func editorImageThumbnailConfiguration(
        for session: DocumentSession, presentation: MarkdownEditorDevelopmentPresentation
    ) -> EditorImageThumbnailConfiguration? {
        guard presentation == .inlineFoldRevealWithLinkFolding, shouldUseWYSIWYGPresentation,
              let rootURL = workspaceRootURL, let documentURL = session.fileURL,
              let rel = try? WorkspaceRootContainment.relativePath(for: documentURL, rootURL: rootURL)
        else { return nil }
        return EditorImageThumbnailConfiguration(
            loader: registry.editorImageThumbnailAdapter, rootURL: rootURL,
            documentDirectoryRelativePath: (rel as NSString).deletingLastPathComponent,
            refreshProxy: workspaceRootContext.editorImageThumbnailRefreshProxy
        )
    }

    func refreshEditorImageThumbnails(previousSnapshot: WorkspaceFileSnapshot?,
                                      currentSnapshot: WorkspaceFileSnapshot)
    {
        guard let previousSnapshot else { return }
        workspaceRootContext.editorImageThumbnailRefreshProxy.invalidateThumbnails(
            forWorkspaceRelativePaths: WorkspaceImageThumbnailRefreshPaths.changedRasterPaths(
                from: previousSnapshot, to: currentSnapshot
            )
        )
    }

    var editorImageAssetInserter: EditorImageAssetInserter? {
        guard let authority = eligibleImageAssetAuthority(for: shownSession) else { return nil }
        let location = authority.location
        let identity = authority.identity
        let documentAuthority = authority.authority
        return { [weak self, weak session = shownSession] assets in
            guard let session else { return EditorImageAssetInsertion(relativePaths: []) }
            return await self?.insertEditorImageAssetsIfAllowed(
                assets, session: session, location: location, identity: identity, documentAuthority: documentAuthority
            ) ?? EditorImageAssetInsertion(relativePaths: [])
        }
    }

    private func eligibleImageAssetAuthority(
        for session: DocumentSession
    ) -> RetainedEditorImageAssetDocumentAuthority? {
        let id = ObjectIdentifier(session)
        guard workspaceRootURL != nil,
              !hasWorkspaceMutationRecoveryLoadFailure,
              registry.workspaceMutationNamespaceDepth == 0,
              registry.workspaceMutationRecoveries.isEmpty,
              registry.table[session: id].indeterminateWrite == nil,
              registry.table[session: id].indeterminateWriteContext == nil,
              !registry.table[session: id].hasIndeterminateMutation,
              let installedRoot = workspaceRootContext.workspaceSearchRootAuthority,
              let proof = retainedEditorImageAssetDocumentProof(for: session),
              proof.location.rootAuthority == installedRoot,
              let retained = registry.table[session: id].imageAssetAuthority,
              retained.matches(location: proof.location, identity: proof.identity)
        else { return nil }
        return retained
    }

    private func retainedEditorImageAssetDocumentProof(
        for session: DocumentSession
    ) -> (location: WorkspaceFileSystemLocation, identity: WorkspaceFileSystemIdentity)? {
        let id = ObjectIdentifier(session)
        if let binding = registry.table[session: id].anchoredFileBinding { return (binding.location, binding.identity) }
        if case let .proven(proof)? = registry.table[session: id].unanchoredOwnershipProof,
           let installedLocation = proof.installedWorkspaceLocation
        { return (installedLocation, proof.identity) }
        return nil
    }

    /// Publishes only an authority captured before the coherent load that produced this binding.
    /// With no prepared authority, an exact existing cache may survive; otherwise insertion is
    /// fail-closed. A replacement may advance only through the cached parent lineage. Bootstrap
    /// is reserved for an initial binding or an explicitly preauthorized destination.
    func installEditorImageAssetDocumentAuthority(
        for session: DocumentSession, location: WorkspaceFileSystemLocation,
        identity: WorkspaceFileSystemIdentity, preparedAuthority: PreparedEditorImageAssetDocumentAuthority?,
        allowsBootstrapWithoutRetainedLineage: Bool
    ) {
        let id = ObjectIdentifier(session)
        let retained = registry.table[session: id].imageAssetAuthority
        if retained?.matches(location: location, identity: identity) == true { return }
        guard let preparedAuthority, preparedAuthority.matches(location: location, identity: identity) else { return }
        if let retained {
            guard retained.authority.hasSameRetainedParentLineage(as: preparedAuthority.authority) else { return }
        } else if !allowsBootstrapWithoutRetainedLineage {
            return
        }
        registry.table[session: id].imageAssetAuthority = RetainedEditorImageAssetDocumentAuthority(preparedAuthority)
    }

    func discardEditorImageAssetDocumentAuthority(for session: DocumentSession) {
        registry.table[session: ObjectIdentifier(session)].imageAssetAuthority = nil
    }

    func rebindEditorImageAssetDocumentAuthorityAfterSave(
        for session: DocumentSession, location: WorkspaceFileSystemLocation,
        replacing previousIdentity: WorkspaceFileSystemIdentity, with identity: WorkspaceFileSystemIdentity
    ) -> PreparedEditorImageAssetDocumentAuthority? {
        guard identity != previousIdentity,
              let retained = registry.table[session: ObjectIdentifier(session)].imageAssetAuthority,
              retained.matches(location: location, identity: previousIdentity)
        else { return nil }
        return try? SecurityScopedAccess.withAccess(to: location.securityScopedURL) {
            let authority = try retained.authority.rebindDocument(expectedIdentity: identity)
            return PreparedEditorImageAssetDocumentAuthority(
                location: location,
                identity: identity,
                authority: authority
            )
        }
    }

    // swiftlint:disable:next function_body_length
    private func insertEditorImageAssetsIfAllowed(
        _ assets: [EditorImageAsset], session: DocumentSession, location: WorkspaceFileSystemLocation,
        identity: WorkspaceFileSystemIdentity, documentAuthority: EditorImageAssetDocumentAuthority
    ) async -> EditorImageAssetInsertion {
        guard let retained = eligibleImageAssetAuthority(for: session),
              retained.matches(location: location, identity: identity),
              retained.authority === documentAuthority
        else { return EditorImageAssetInsertion(relativePaths: []) }

        let lease = WorkspaceImageAssetInsertionLease(
            appState: self, rootURL: documentAuthority.location.rootAuthority.originalRootURL
        )
        let assetFolder = preferences.assetFolderRelativePath
        let discardHandler = workspaceRootContext.editorImageAssetDiscardEventHandler
        let onDocumentChanged: @MainActor @Sendable () -> Void = { [weak self] in
            self?.present(EditorImagePasteError.documentChanged, title: "Paste Interrupted")
        }
        do {
            let placement = try await Task.detached(priority: .userInitiated) {
                try SecurityScopedAccess.withAccess(to: documentAuthority.location.securityScopedURL) {
                    try placeEditorImageAssets(
                        assets: assets, assetFolderRelativePath: assetFolder,
                        documentAuthority: documentAuthority, managesSecurityScope: false
                    )
                }
            }.value
            refreshWorkspaceAfterFileSystemChange()
            let cleanupScope = placement.createdAssets.first?.directory.rootAuthority.securityScopedURL
                ?? placement.documentAuthority.location.securityScopedURL
            return EditorImageAssetInsertion(
                relativePaths: placement.relativePaths,
                validateBeforeCommit: { [weak self] in
                    let isValid = await Task.detached(priority: .userInitiated) {
                        do {
                            try SecurityScopedAccess
                                .withAccess(to: placement.documentAuthority.location.securityScopedURL) {
                                    try validateEditorImageAssetPlacementForCommit(placement)
                                }
                            return true
                        } catch { return false }
                    }.value
                    if !isValid {
                        self?.present(
                            WorkspaceAnchoredFileSystemError.namespaceChanged,
                            title: "Image Location Changed"
                        )
                    }
                    return isValid
                },
                onDocumentChanged: onDocumentChanged,
                commit: { lease.release() },
                discard: { [weak self] in
                    defer { lease.release() }
                    let outcome = await Task.detached(priority: .utility) {
                        discardEditorImageAssets(
                            placement.createdAssets, rootURL: cleanupScope, eventHandler: discardHandler
                        )
                    }.value
                    if outcome.didChangeWorkspace { self?.refreshWorkspaceAfterFileSystemChange() }
                    if let issue = outcome.userFacingIssue {
                        self?.present(issue, title: "Image Cleanup Needs Attention")
                    }
                }
            )
        } catch EditorImagePasteError.cannotConvertTIFF where assets.count == 1 {
            lease.release()
            if case let .tiff(_, fallback?) = assets[0], !fallback.isEmpty {
                return EditorImageAssetInsertion(fallbackText: fallback, onDocumentChanged: onDocumentChanged)
            }
            present(EditorImagePasteError.cannotConvertTIFF, title: "Could Not Insert Image")
            return EditorImageAssetInsertion(relativePaths: [])
        } catch {
            lease.release()
            if (error as? EditorImageAssetPlacementRollbackError)?.didChangeWorkspace == true {
                refreshWorkspaceAfterFileSystemChange()
            }
            present(error, title: "Could Not Insert Image")
            return EditorImageAssetInsertion(relativePaths: [])
        }
    }
}
