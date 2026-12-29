import Darwin
import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

let editorImagePathComps: @Sendable (String) -> [String] = {
    $0.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
}

private let statID: @Sendable (stat) -> WSFileID = {
    WSFileID(device: UInt64(UInt32(bitPattern: $0.st_dev)), inode: UInt64($0.st_ino))
}

func withScopedImageLoc<T>(_ loc: FSLocation, _ body: () throws -> T) rethrows -> T {
    try SecurityScopedAccess.withAccess(to: loc.securityScopedURL, body)
}

struct EditorImageDirectoryLineage: Equatable, Sendable {
    let root: FSRootAuthority, comps: [String], ids: [WSFileID]

    static func capture(root: FSRootAuthority, comps: [String]) throws -> Self {
        try Self(root: root, comps: comps, ids: walk(root: root, comps: comps).ids)
    }

    func validate() throws {
        try validateChain { _ in () }
    }

    func validateChain<R>(_ body: (Int32) throws -> R) throws -> R {
        try Self.walk(root: root, comps: comps, expectedIDs: ids, body: body).result
    }

    func sameAs(_ other: Self) -> Bool {
        root == other.root && comps.count == other.comps.count && ids == other.ids
            && zip(comps, other.comps).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
    }

    static func walk<R>(
        root: FSRootAuthority, comps: [String], expectedIDs: [WSFileID]? = nil, body: (Int32) throws -> R = { _ in () }
    ) throws -> (ids: [WSFileID], result: R) {
        try root.proveSelectedSpellingNamesCapturedIdentity(selectedRootURL: root.originalRootURL)
        let dirID: (Int32) throws -> WSFileID = { fd in
            var st = stat()
            guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { throw WSFSError.namespaceChanged }
            return statID(st)
        }
        var fd = root.canonicalRootURL.path(percentEncoded: false).withCString {
            Darwin.open($0, O_SEARCH | O_DIRECTORY | O_CLOEXEC)
        }
        guard fd >= 0 else { throw WSFSError.namespaceChanged }; defer { Darwin.close(fd) }
        var ids: [WSFileID] = []; ids.reserveCapacity(comps.count + 1)
        let record: (WSFileID) throws -> Void = { id in
            if let exp = expectedIDs,
               ids.count >= exp.count || exp[ids.count] != id { throw WSFSError.namespaceChanged }
            ids.append(id)
        }
        let rootID = try dirID(fd)
        guard rootID == root.directoryMutationExpectation.identity else { throw WSFSError.namespaceChanged }
        try record(rootID)
        for comp in comps {
            let next = comp.withCString { Darwin.openat(fd, $0, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard next >= 0 else {
                let code = errno
                throw (code == ELOOP || code == ENOTDIR) ? WSFSError.symbolicLink
                    : (code == ENOENT ? .missing : .namespaceChanged)
            }
            do { try record(dirID(next)) } catch { Darwin.close(next); throw error }
            Darwin.close(fd); fd = next
        }
        if let exp = expectedIDs, ids.count != exp.count { throw WSFSError.namespaceChanged }
        return try (ids, body(fd))
    }

    static func regID(parent: Int32, leaf: String) throws -> WSFileID {
        var st = stat()
        guard leaf.withCString({ Darwin.fstatat(parent, $0, &st, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw errno == ENOENT ? WSFSError.missing : .unreadable
        }
        let kind = st.st_mode & S_IFMT; if kind == S_IFLNK { throw WSFSError.symbolicLink }
        guard kind == S_IFREG else { throw WSFSError.notRegularFile }; return statID(st)
    }
}

// swiftlint:disable:next type_name
typealias RetainedEditorImageAssetDocumentAuthority = PreparedEditorImageAssetDocumentAuthority

// swiftlint:disable:next type_name
struct PreparedEditorImageAssetDocumentAuthority: @unchecked Sendable {
    let location: FSLocation, identity: WSFileID, lineage: EditorImageDirectoryLineage, leaf: String, token: UUID

    init(location: FSLocation, expected: WSFileID? = nil) throws {
        let comps = editorImagePathComps(location.relativePath)
        guard let leaf = comps.last else { throw WSFSError.missing }
        let parents = Array(comps.dropLast()), root = location.rootAuthority
        let (ids, leafID) = try EditorImageDirectoryLineage.walk(root: root, comps: parents) {
            try EditorImageDirectoryLineage.regID(parent: $0, leaf: leaf)
        }
        if let expected, leafID != expected { throw WSFSError.namespaceChanged }
        let lin = EditorImageDirectoryLineage(root: root, comps: parents, ids: ids); try lin.validate()
        self.location = location; identity = leafID; lineage = lin; self.leaf = leaf; token = UUID()
    }

    init(_ prepared: Self) {
        self = prepared
    }

    func matches(location cand: FSLocation, identity candID: WSFileID) -> Bool {
        location == cand && identity == candID
    }

    func validate() throws {
        let leafID = try lineage.validateChain { try EditorImageDirectoryLineage.regID(parent: $0, leaf: leaf) }
        guard leafID == identity else { throw WSFSError.namespaceChanged }
    }

    func validateLoadedIdentityAndNamespace(_ loadedID: WSFileID) throws {
        guard loadedID == identity else { throw WSFSError.namespaceChanged }; try validate()
    }

    func rebind(expected: WSFileID) throws -> Self {
        let rebound = try Self(location: location, expected: expected)
        guard lineage.sameAs(rebound.lineage) else { throw WSFSError.namespaceChanged }; return rebound
    }
}

struct PreparedEditorImageAssetDocumentRead: @unchecked Sendable {
    let result: MarkdownFileReadResult, preparedAuthority: PrepImgAuth
}

struct PreparedImageAssetDestinationAuthority: @unchecked Sendable {
    let location: FSLocation, lineage: EditorImageDirectoryLineage
    func validateParentNamespaceBinding() throws {
        try withScopedImageLoc(location) { try lineage.validate() }
    }

    func bindWrittenDocument(expectedIdentity: WSFileID) throws -> PrepImgAuth {
        try withScopedImageLoc(location) {
            try lineage.validate(); let auth = try PrepImgAuth(location: location, expected: expectedIdentity)
            guard lineage.sameAs(auth.lineage) else { throw WSFSError.namespaceChanged }; return auth
        }
    }
}

func prepareEditorImageAssetDocumentDestinationAuthority(
    at loc: FSLocation
) throws -> PreparedImageAssetDestinationAuthority {
    try withScopedImageLoc(loc) {
        let comps = editorImagePathComps(loc.relativePath); guard !comps.isEmpty else { throw WSFSError.missing }
        let lin = try EditorImageDirectoryLineage.capture(root: loc.rootAuthority, comps: Array(comps.dropLast()))
        return PreparedImageAssetDestinationAuthority(location: loc, lineage: lin)
    }
}

func prepareEditorImageAssetDocumentAuthority(at loc: FSLocation, expecting id: WSFileID? = nil) throws -> PrepImgAuth {
    try withScopedImageLoc(loc) { try PrepImgAuth(location: loc, expected: id) }
}

func prepareEditorImageAssetDocumentRead(
    fileStore: MarkdownFileStore, at loc: FSLocation, expecting id: WSFileID? = nil
) throws -> PreparedEditorImageAssetDocumentRead {
    try withScopedImageLoc(loc) {
        let prep = try PrepImgAuth(location: loc, expected: id)
        let res = try fileStore.load(at: loc, expecting: prep.identity)
        try prep.validateLoadedIdentityAndNamespace(res.metadata.identity)
        return PreparedEditorImageAssetDocumentRead(result: res, preparedAuthority: prep)
    }
}

final class WorkspaceEditorImageThumbnailAdapter: EditorImageThumbnailLoading {
    private let provider: any WorkspaceImageThumbnailLoading
    init(provider: any WorkspaceImageThumbnailLoading) {
        self.provider = provider
    }

    func loadThumbnail(
        rootURL: URL, documentDirectoryRelativePath: String, source: String, maxPixelSize: Int
    ) async -> EditorImageThumbnailOutcome {
        switch await provider.loadThumbnail(
            rootURL: rootURL, documentDirectoryRelativePath: documentDirectoryRelativePath,
            source: source, maxPixelSize: maxPixelSize
        ) {
        case let .ready(th):
            .ready(EditorImageThumbnail(
                pngData: th.pngData, pixelWidth: th.pixelWidth, pixelHeight: th.pixelHeight,
                resolvedWorkspaceRelativePath: th.resolvedWorkspaceRelativePath,
                contentModificationDate: th.contentModificationDate
            ))
        case let .stayRaw(reason): .stayRaw(reason)
        case let .failed(err):
            .failed(err == .missingFile ? .missingFile : err == .unreadableFile ? .unreadableFile
                : err == .decodeFailed ? .decodeFailed : .emptyImage)
        }
    }
}

@MainActor final class WorkspaceImageAssetInsertionLease {
    private let id = UUID()
    private weak var registry: AppDocumentRegistry?
    private var context: WorkspaceRootContext?

    init(appState: AppState, rootURL: URL) {
        let ctx = appState.workspaceRootContext; context = ctx; registry = appState.registry
        ctx.workspaceImageAssetInsertionCount += 1
        appState.registry.activeImageInsertions[id] = (RegisteredWindowState(window: appState.windowState), rootURL)
    }

    deinit {
        guard let ctx = context else { return }
        let (reg, id) = (registry, id); Task { @MainActor in Self.release(ctx, reg, id) }
    }

    func release() {
        guard let ctx = context else { return }; context = nil; Self.release(ctx, registry, id)
    }

    private static func release(_ ctx: WorkspaceRootContext, _ reg: AppDocumentRegistry?, _ id: UUID) {
        if ctx.workspaceImageAssetInsertionCount > 0 { ctx.workspaceImageAssetInsertionCount -= 1 }
        reg?.activeImageInsertions[id] = nil
    }
}

@MainActor extension AppState {
    func editorImageThumbnailConfiguration(
        for ses: DocumentSession, presentation: MarkdownEditorDevelopmentPresentation
    ) -> EditorImageThumbnailConfiguration? {
        guard presentation == .inlineFoldRevealWithLinkFolding, shouldUseWYSIWYGPresentation,
              let root = workspaceRootURL, let docURL = ses.fileURL,
              let rel = try? WorkspaceRootContainment.relativePath(for: docURL, rootURL: root) else { return nil }
        return EditorImageThumbnailConfiguration(
            loader: registry.editorImageThumbnailAdapter, rootURL: root,
            documentDirectoryRelativePath: (rel as NSString).deletingLastPathComponent,
            refreshProxy: workspaceRootContext.editorImageThumbnailRefreshProxy
        )
    }

    func refreshEditorImageThumbnails(previousSnapshot: WorkspaceFileSnapshot?,
                                      currentSnapshot: WorkspaceFileSnapshot)
    {
        guard let prevSnap = previousSnapshot else { return }
        let prev = Dictionary(uniqueKeysWithValues: prevSnap.entries.map { ($0.relativePath, $0) })
        let curr = Dictionary(uniqueKeysWithValues: currentSnapshot.entries.map { ($0.relativePath, $0) })
        let paths = Set(prev.keys).union(curr.keys).filter { path in
            prev[path] != curr[path] && (prev[path]?.kind == .image || curr[path]?.kind == .image)
                && MarkdownImageAssetPolicy.isAllowedPathExtension((path as NSString).pathExtension)
        }.sorted()
        workspaceRootContext.editorImageThumbnailRefreshProxy.invalidateThumbnails(forWorkspaceRelativePaths: paths)
    }

    var editorImageAssetInserter: EditorImageAssetInserter? {
        guard let auth = eligibleImageAuthority(for: shownSession) else { return nil }
        return { [weak self, weak ses = shownSession] assets in
            guard let ses else { return EditorImageAssetInsertion(relativePaths: []) }
            return await self?.insertImagesIfAllowed(assets, ses: ses, auth: auth) ?? .init(relativePaths: [])
        }
    }

    private func eligibleImageAuthority(for ses: DocumentSession) -> PrepImgAuth? {
        let rec = registry[ses]; var proof: (FSLocation, WSFileID)?
        if let bind = rec.anchoredFileBinding {
            proof = (bind.location, bind.identity)
        } else if case let .proven(un)? = rec.unanchoredOwnershipProof, let loc = un.installedWorkspaceLocation {
            proof = (loc, un.identity)
        }
        guard workspaceRootURL != nil, !hasWorkspaceMutationRecoveryLoadFailure,
              registry.workspaceMutationNamespaceDepth == 0, registry.mutationRecoveries.isEmpty,
              rec.indeterminateWrite == nil, rec.indeterminateWriteContext == nil, !rec.hasIndeterminateMutation,
              let root = workspaceRootContext.workspaceSearchRootAuthority, let proof, proof.0.rootAuthority == root,
              let ret = rec.imageAssetAuthority, ret.matches(location: proof.0, identity: proof.1) else { return nil }
        return ret
    }

    func installEditorImageAssetDocumentAuthority(
        for ses: DocumentSession, location: FSLocation, identity: WSFileID,
        preparedAuthority: PrepImgAuth?, allowsBootstrapWithoutRetainedLineage: Bool
    ) {
        let ret = registry[ses].imageAssetAuthority
        if ret?.matches(location: location, identity: identity) == true { return }
        guard let prep = preparedAuthority, prep.matches(location: location, identity: identity) else { return }
        if let ret {
            guard ret.lineage.sameAs(prep.lineage) else { return }
        } else if !allowsBootstrapWithoutRetainedLineage { return }
        registry[ses].imageAssetAuthority = prep
    }

    func discardEditorImageAssetDocumentAuthority(for ses: DocumentSession) {
        registry[ses].imageAssetAuthority = nil
    }

    func rebindEditorImageAssetDocumentAuthorityAfterSave(
        for ses: DocumentSession, location: FSLocation, replacing prevID: WSFileID, with id: WSFileID
    ) -> PrepImgAuth? {
        guard id != prevID, let ret = registry[ses].imageAssetAuthority,
              ret.matches(location: location, identity: prevID) else { return nil }
        return try? withScopedImageLoc(location) { try ret.rebind(expected: id) }
    }

    private func insertImagesIfAllowed(
        _ assets: [EditorImageAsset], ses: DocumentSession, auth: PrepImgAuth
    ) async -> EditorImageAssetInsertion {
        guard let ret = eligibleImageAuthority(for: ses), ret.matches(location: auth.location, identity: auth.identity),
              ret.token == auth.token else { return EditorImageAssetInsertion(relativePaths: []) }
        let folder = preferences.assetFolderRelativePath, rootURL = auth.location.rootAuthority.originalRootURL
        let lease = WorkspaceImageAssetInsertionLease(appState: self, rootURL: rootURL)
        let handler = workspaceRootContext.editorImageAssetDiscardEventHandler
        let onChanged: @MainActor @Sendable () -> Void = { [weak self] in
            self?.present(EditorImagePasteError.documentChanged, title: "Paste Interrupted")
        }
        do {
            let placement = try await Task.detached(priority: .userInitiated) {
                try withScopedImageLoc(auth.location) {
                    try placeEditorImageAssets(
                        assets: assets, assetFolderRelativePath: folder, documentAuthority: auth,
                        managesSecurityScope: false
                    )
                }
            }.value
            refreshWorkspaceAfterFileSystemChange()
            return makeInsertion(placement, lease: lease, handler: handler, onChanged: onChanged)
        } catch EditorImagePasteError.cannotConvertTIFF where assets.count == 1 {
            lease.release()
            if case let .tiff(_, fb?) = assets[0], !fb.isEmpty {
                return EditorImageAssetInsertion(fallbackText: fb, onDocumentChanged: onChanged)
            }
            present(EditorImagePasteError.cannotConvertTIFF, title: "Could Not Insert Image")
            return EditorImageAssetInsertion(relativePaths: [])
        } catch {
            lease.release()
            if (error as? EditorImageAssetPlacementRollbackError)?.didChangeWorkspace == true {
                refreshWorkspaceAfterFileSystemChange()
            }
            present(error, title: "Could Not Insert Image"); return EditorImageAssetInsertion(relativePaths: [])
        }
    }

    private func makeInsertion(
        _ placement: EditorImageAssetPlacement, lease: WorkspaceImageAssetInsertionLease,
        handler: EditorImageAssetDiscardEventHandler?, onChanged: @escaping @MainActor @Sendable () -> Void
    ) -> EditorImageAssetInsertion {
        let scope = placement.createdAssets.first?.published.location.securityScopedURL
            ?? placement.documentAuthority.location.securityScopedURL
        return EditorImageAssetInsertion(
            relativePaths: placement.relativePaths,
            validateBeforeCommit: { [weak self] in
                let ok = await Task.detached(priority: .userInitiated) {
                    do {
                        try withScopedImageLoc(placement.documentAuthority.location) {
                            try validateEditorImageAssetPlacementForCommit(placement)
                        }; return true
                    } catch { return false }
                }.value
                if !ok { self?.present(WSFSError.namespaceChanged, title: "Image Location Changed") }; return ok
            },
            onDocumentChanged: onChanged, commit: { lease.release() },
            discard: { [weak self] in
                defer { lease.release() }
                let (changed, issue) = await Task.detached(priority: .utility) {
                    discardEditorImageAssets(placement.createdAssets, rootURL: scope, eventHandler: handler)
                }.value
                if changed { self?.refreshWorkspaceAfterFileSystemChange() }
                if let issue { self?.present(issue, title: "Image Cleanup Needs Attention") }
            }
        )
    }
}
