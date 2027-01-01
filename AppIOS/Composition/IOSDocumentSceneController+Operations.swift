import EditorKitIOS
import Foundation
import MarkdownCore
import WorkspaceCore
import WorkspaceKitIOS

extension IOSDocumentSceneController {
    /// Mints a grant for an explicit picker/OS Open URL. Browser rows and
    /// preview links use openSelectedURL and existing descriptors.
    func openPickedURL(_ url: URL, scope: IOSWorkspaceScope) async throws {
        try await waitForRecentTransition(preserving: nil)
        try beginTransition()
        defer { finishTransition() }
        try await closeCurrent()
        let oldGrant = currentGrant
        let grant = try await workspace.open(selectedURL: url, scope: scope)
        provisionalGrantID = grant.workspaceID
        provisionalGrantInvalidated = false
        defer {
            provisionalGrantID = nil
            provisionalGrantInvalidated = false
        }
        let fresh = try await refreshProvisionalGrant(grant)
        let pickedLocation = try resolvePickedLocation(
            url: url,
            scope: scope,
            fresh: fresh,
            grant: grant,
            oldGrant: oldGrant
        )
        if let old = oldGrant, old.workspaceID != grant.workspaceID { _ = workspace.invalidate(old.workspaceID) }
        guard !provisionalGrantInvalidated else {
            _ = workspace.invalidate(grant.workspaceID)
            throw IOSWorkspaceFailure.grantChanged
        }
        currentGrant = grant
        grantIsCurrent = true
        workspaceSnapshot = fresh
        clearUnavailableReasonForCurrentGrant()
        publish()
        if let location = pickedLocation {
            do {
                try await install(location, initialText: nil)
            } catch {
                if handle == nil, !retainsPendingSelection(after: error, grant: grant) {
                    _ = workspace.invalidate(grant.workspaceID)
                    currentGrant = nil
                    grantIsCurrent = false
                    workspaceSnapshot = nil
                }
                throw error
            }
        }
    }

    private func refreshProvisionalGrant(_ grant: IOSWorkspaceGrant) async throws -> IOSWorkspaceSnapshot {
        do {
            let fresh = try await workspace.refresh(grant)
            guard !provisionalGrantInvalidated, fresh.workspaceID == grant.workspaceID,
                  fresh.accessGeneration == grant.accessGeneration else { throw IOSWorkspaceFailure.grantChanged }
            return fresh
        } catch {
            _ = workspace.invalidate(grant.workspaceID)
            throw error
        }
    }

    private func resolvePickedLocation(
        url: URL, scope: IOSWorkspaceScope, fresh: IOSWorkspaceSnapshot,
        grant: IOSWorkspaceGrant, oldGrant: IOSWorkspaceGrant?
    ) throws -> IOSFileLocation? {
        guard scope == .singleFile else { return nil }
        do {
            return try pickedDocumentLocation(for: url, in: fresh)
        } catch {
            if retainsPendingSelection(after: error, grant: grant, invalidated: provisionalGrantInvalidated) {
                if let old = oldGrant, old.workspaceID != grant.workspaceID {
                    _ = workspace.invalidate(old.workspaceID)
                }
                currentGrant = grant
                grantIsCurrent = true
                workspaceSnapshot = fresh
                clearUnavailableReasonForCurrentGrant()
                publish()
            } else {
                _ = workspace.invalidate(grant.workspaceID)
            }
            throw error
        }
    }

    func openSelectedURL(_ url: URL, scope: IOSWorkspaceScope) async throws {
        try await waitForRecentTransition(preserving: currentGrant)
        guard scope == .singleFile, let location = documentLocation(for: url) else {
            throw IOSDocumentFailure.access(.outsideGrant)
        }
        if let handle, Self.sameLocation(handle.location, location) { return }
        try beginTransition()
        defer { finishTransition() }
        try await closeCurrent()
        try await install(location, initialText: nil)
    }

    func createDocument(at parent: IOSFileLocation) async throws {
        let location = try newDocumentLocation(in: parent)
        try beginTransition()
        defer { finishTransition() }
        try await closeCurrent()
        try await install(location, initialText: "")
        if grantIsCurrent, let grant = currentGrant, let fresh = try? await workspace.refresh(grant),
           grantIsCurrent, currentGrant?.workspaceID == grant.workspaceID,
           currentGrant?.accessGeneration == grant.accessGeneration
        { workspaceSnapshot = fresh }
    }

    func install(_ location: IOSFileLocation, initialText: String?) async throws {
        guard grantIsCurrent, let grant = currentGrant, location.workspaceID == grant.workspaceID,
              location.accessGeneration == grant.accessGeneration else { throw IOSWorkspaceFailure.grantChanged }
        guard case let .success(reservation) = admission.begin(documentID: IOSDocumentIdentity(rawValue: UUID())) else {
            throw IOSDocumentFailure.unavailable
        }
        var adopted = false
        defer { if !adopted { admission.end(reservation) } }
        let lease = try workspace.acquireLease(for: grant)
        isOpeningDocument = true
        publish()
        defer { isOpeningDocument = false }
        let opened: IOSDocumentHandle
        do {
            opened = if let initialText {
                try await documents.create(at: location, initialText: initialText, lease: lease)
            } else {
                try await documents.open(location, lease: lease)
            }
        } catch {
            lease.release()
            throw error
        }
        admission.end(reservation)
        guard case let .success(ticket) = admission.begin(documentID: opened.identity) else {
            _ = try? await documents.close(opened.identity)
            throw IOSDocumentFailure.unavailable
        }
        ownedTicket = ticket
        adopted = true
        handle = opened
        let binding = UUID()
        bindingID = binding
        let state = documents.state(for: opened.identity)
        lastEditorRevision = IOSDocumentRevision(documentID: opened.identity, version: opened.session.version)
        lastEditorDirty = opened.session.isDirty
        editor.attach(IOSSourceEditorDocumentBinding(
            bindingID: binding, identity: opened.identity, session: opened.session,
            accessGeneration: state?.accessGeneration ?? location.accessGeneration,
            canWrite: (state?.canWrite ?? false) && grantIsCurrent && !transitioning
        ))
        updateEditorAccess()
        renderedRevision = nil
        requestRender(immediate: true)
        publish()
        guard grantIsCurrent, !lease.isReleased, currentGrant?.workspaceID == grant.workspaceID,
              currentGrant?.accessGeneration == grant.accessGeneration else { throw IOSWorkspaceFailure.grantChanged }
    }

    func newDocumentLocation(in parent: IOSFileLocation) throws -> IOSFileLocation {
        guard grantIsCurrent, let grant = currentGrant, grant.scope == .directory,
              parent.workspaceID == grant.workspaceID, parent.accessGeneration == grant.accessGeneration
        else { throw IOSDocumentFailure.access(.outsideGrant) }
        let rootParent = parent.relativePath.isEmpty &&
            parent.fileURL.path(percentEncoded: false).utf8
            .elementsEqual(grant.rootURL.path(percentEncoded: false).utf8)
        let flat = Self.flatten(workspaceSnapshot?.entries ?? [])
        let knownDir = flat.contains {
            guard case .directory = $0.kind, case .available(canWrite: true) = $0.availability else { return false }
            return Self.sameLocation($0.location, parent) &&
                $0.location.fileURL.path(percentEncoded: false).utf8
                .elementsEqual(parent.fileURL.path(percentEncoded: false).utf8)
        }
        guard rootParent || knownDir else { throw IOSDocumentFailure.access(.outsideGrant) }
        let occupied = Set(flat.map { Data($0.location.relativePath.utf8) })
        let ext = preferredNewDocumentExtension == "mdx" ? "mdx" : "md"
        for index in 1 ... 1000 {
            let name = index == 1 ? "Untitled.\(ext)" : "Untitled \(index).\(ext)"
            let relative = parent.relativePath.isEmpty ? name : parent.relativePath + "/" + name
            guard WorkspaceRelativePath(spelling: relative) != nil else { throw IOSWorkspaceFailure.invalidPath }
            if occupied.contains(Data(relative.utf8)) { continue }
            var path = grant.rootURL.path(percentEncoded: false)
            if !path.hasSuffix("/") { path.append("/") }
            path.append(relative)
            var components = URLComponents()
            components.scheme = "file"
            components.path = path
            guard let url = components.url else { throw IOSWorkspaceFailure.invalidPath }
            return IOSFileLocation(
                workspaceID: grant.workspaceID, accessGeneration: grant.accessGeneration,
                relativePath: relative, fileURL: url, resourceID: nil
            )
        }
        throw IOSWorkspaceFailure.alreadyExists
    }

    func documentLocation(for url: URL) -> IOSFileLocation? {
        guard let entry = documentEntry(for: url), case .available = entry.availability else { return nil }
        return entry.location
    }

    func documentEntry(for url: URL) -> IOSWorkspaceEntry? {
        guard grantIsCurrent, let grant = currentGrant, let tree = workspaceSnapshot,
              tree.workspaceID == grant.workspaceID, tree.accessGeneration == grant.accessGeneration else { return nil }
        return Self.documentEntry(for: url, in: tree)
    }

    static func documentEntry(for url: URL, in tree: IOSWorkspaceSnapshot) -> IOSWorkspaceEntry? {
        guard url.isFileURL else { return nil }
        let targetPath = url.path(percentEncoded: false)
        return flatten(tree.entries).first {
            guard case .document = $0.kind else { return false }
            return $0.location.fileURL.isFileURL &&
                $0.location.fileURL.path(percentEncoded: false).utf8.elementsEqual(targetPath.utf8)
        }
    }

    static func flatten(_ entries: [IOSWorkspaceEntry]) -> [IOSWorkspaceEntry] {
        var result: [IOSWorkspaceEntry] = []
        result.reserveCapacity(entries.count)
        func walk(_ list: [IOSWorkspaceEntry]) {
            for entry in list {
                result.append(entry)
                if !entry.children.isEmpty { walk(entry.children) }
            }
        }
        walk(entries)
        return result
    }

    static func sameLocation(_ lhs: IOSFileLocation, _ rhs: IOSFileLocation) -> Bool {
        lhs.workspaceID == rhs.workspaceID && lhs.accessGeneration == rhs.accessGeneration &&
            lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
    }

    func pickedDocumentLocation(for url: URL, in tree: IOSWorkspaceSnapshot? = nil) throws -> IOSFileLocation {
        guard let entry = tree.map({ Self.documentEntry(for: url, in: $0) }) ?? documentEntry(for: url) else {
            throw IOSDocumentFailure.access(.unsupportedType)
        }
        switch entry.availability {
        case .available: return entry.location
        case .downloading: throw IOSDocumentFailure.access(.downloading)
        case .offline: throw IOSDocumentFailure.access(.offline)
        case .unavailable: throw IOSDocumentFailure.access(.unavailable)
        case .removed: throw IOSDocumentFailure.access(.notFound)
        }
    }

    func retainsPendingSelection(after error: Error, grant: IOSWorkspaceGrant, invalidated: Bool = false) -> Bool {
        let failure: IOSWorkspaceFailure? = if let docFailure = error as? IOSDocumentFailure,
                                               case let .access(reason) = docFailure
        {
            reason
        } else {
            error as? IOSWorkspaceFailure
        }
        guard failure == .downloading || failure == .offline, grant.scope == .singleFile,
              !invalidated else { return false }
        if currentGrant?.workspaceID == grant.workspaceID {
            return grantIsCurrent && currentGrant?.accessGeneration == grant.accessGeneration
        }
        return true
    }
}
