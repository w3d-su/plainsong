import AppKit
import Foundation
import MarkdownCore
import UniformTypeIdentifiers
import WorkspaceKit

@MainActor extension AppState {
    static var supportedContentTypes: [UTType] {
        ["md", "markdown", "mdx"].compactMap { UTType(filenameExtension: $0) }
    }

    var hasOpenDocument: Bool {
        shownSession.fileURL != nil
    }

    var windowTitle: String {
        workspaceRootURL?.lastPathComponent ?? shownSession.fileURL?.lastPathComponent ?? "Plainsong"
    }

    var canSave: Bool {
        guard let url = sessionStateURL(for: shownSession) else { return false }
        let rec = registry[shownSession], urlRec = registry[url]
        return !hasWorkspaceMutationRecoveryLoadFailure && !registry.isSaving && !rec.isSaveAsPanelOpen
            && !hasPendingEditorSource(for: shownSession) && rec.externalReloadTask == nil
            && rec.externalDiskInspectionTask == nil && rec.indeterminateWrite == nil
            && !rec.hasMutationWriteFence && !rec.hasIndeterminateMutation && !urlRec.isDetached
            && urlRec.pendingExternalText == nil && urlRec.pendingExternalFileVersion == nil
            && !isSaveBlockedByWindowPrompt(at: url)
    }

    var canSaveAs: Bool {
        guard let url = sessionStateURL(for: shownSession) else { return false }
        let missing = windowState.missingFilePrompt?.fileURL.matchesPath(url) == true
        return canSave || (missing && !hasWorkspaceMutationRecoveryLoadFailure)
    }

    func restoreLastOpenedFileIfNeeded() {
        let reg = registry; guard WindowOpenAdmission.admits(windowState), !reg.didAttemptRestore else { return }
        reg.didAttemptRestore = true
        restoreWorkspaceMutationOperationRecoveryIfNeeded(); restoreWorkspaceMutationTextRecoveryIfNeeded()
        if let err = reg.workspaceMutationRecoveryLoadErrors.first {
            present(err, title: "Could Not Load Workspace Recovery"); return
        }
        guard reg.workspaceMutationRecoveries.isEmpty, reg.pendingWorkspaceMutationOperationRecoveryRecords.isEmpty,
              reg.pendingWorkspaceMutationTextRecoveryRecords.isEmpty,
              !reg.table.sessions.values.contains(where: { $0.textRecoveryContext != nil }),
              reg.shouldRestoreLastOpenedFile, shownSession.fileURL == nil else { return }
        presentError(title: "Could Not Reopen Last File") {
            if let url = try reg.lastOpenedFileStore.restore() {
                try open(url: url, rememberAsLastOpened: false, preserveWorkspace: false)
            }
        }
    }

    func newFile() {
        guard presentError(title: "Could Not Create File", {
            try refuseWindowFileOpenIfNeeded(); try validateWorkspaceMutationRecoveryStoresLoaded()
        }) else { return }
        let ext = preferences.defaultFileExtension.rawValue
        if let root = workspaceRootURL {
            createWorkspaceFile(named: Self.untitledFileName(in: root, fileExtension: ext), inDirectoryID: nil); return
        }
        let panel = makeSavePanel(name: "Untitled.\(ext)", dir: preferences.defaultFolderURL)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        presentError(title: "Could Not Create File") { try createEmptyFileAndOpen(at: url) }
    }

    static func untitledFileName(in directory: URL, fileExtension: String = "md") -> String {
        var name = "Untitled.\(fileExtension)", num = 2
        while FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) {
            name = "Untitled \(num).\(fileExtension)"; num += 1
        }
        return name
    }

    func createEmptyFileAndOpen(at url: URL) throws {
        guard FileKind(url: url) != nil else { throw AppStateError.unsupportedFile(url) }
        try refuseWindowFileOpenIfNeeded(); try validateWorkspaceMutationRecoveryStoresLoaded(at: url)
        let (loc, exp) = try SecurityScopedAccess.withAccess(to: url) {
            let loc = try FSLocation(fileURL: url), insp = try WorkspaceNoFollowFileInspector.inspectFileTarget(at: loc)
            guard insp.canonicalLocation == loc, !isWorkspaceMutationRecoveryCandidate(loc) else {
                throw AppStateError.invalidSessionIdentity(loc.fileURL)
            }
            let (destID, exp): (WSFileID?, WorkspaceNoFollowFileWriteExpectation) = switch insp.state {
            case let .regular(id): (id, .existing(id))
            case .missing: (nil, .missing)
            }
            let cs = insp.parentIsCaseSensitive
            try validateWorkspaceSaveCopyInventoryOwnership(
                destinationIdentity: destID, refusalURL: loc.fileURL, excluding: nil,
                isExactDestination: { _ in false },
                overlapsDestination: { workspaceSaveCopyLocationsOverlap($0, loc, parentIsCaseSensitive: cs) }
            )
            return (loc, exp)
        }
        try closeWorkspaceForReplacement()
        switch try performAnchoredFileSave(text: "", at: loc, expecting: exp) {
        case .committedAndDurable: break
        case let .notCommitted(res): throw notCommittedFileWriteError(res, destinationURL: loc.fileURL)
        case let .committedButIndeterminate(res):
            throw MarkdownFileStoreError.writeRequiresReconciliation(loc.fileURL, res)
        }
        try open(url: loc.fileURL, rememberAsLastOpened: true, preserveWorkspace: false)
    }

    func openFile() {
        guard presentError(title: "Could Not Open File", {
            try refuseWindowFileOpenIfNeeded(); try validateWorkspaceMutationRecoveryStoresLoaded()
        }) else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false; panel.canChooseDirectories = true; panel.canChooseFiles = true
        panel.allowedContentTypes = Self.supportedContentTypes + [.folder]
        panel.directoryURL = preferences.defaultFolderURL
        panel.message = "Choose a Markdown or MDX file, or a folder workspace."
        if panel.runModal() == .OK, let url = panel.url { openExternalFile(url) }
    }

    func openExternalFile(_ url: URL) {
        let router = KeyWindowRouter.shared
        let admitting = router.facades(in: registry).filter { WindowOpenAdmission.admits($0.windowState) }
        let ordered = NSApp.orderedWindows.compactMap { router.facade(for: $0) }
            .first { fac in admitting.contains { $0 === fac } }
        let home = router.home(for: registry).flatMap { hm in admitting.contains { $0 === hm } ? hm : nil }
        let target = ordered ?? home ?? admitting.first ?? self
        guard target === self else { target.openExternalFile(url); return }
        presentError(title: "Could Not Open File") {
            try open(url: url, rememberAsLastOpened: true, preserveWorkspace: false)
        }
    }

    func save() {
        presentError(title: "Could Not Save File") { try saveCurrentDocument() }
    }

    func saveAs() {
        guard canSaveAs, let url = sessionStateURL(for: shownSession) else { return }
        if windowState.missingFilePrompt?.fileURL.matchesPath(url) == true { saveMissingFileCopy(); return }
        let panel = makeSavePanel(name: url.lastPathComponent, dir: url.deletingLastPathComponent()), ses = shownSession
        let dest = withSaveAsPanelAutosaveFence(for: ses) { panel.runModal() == .OK ? panel.url : nil }
        guard let dest, shownSession === ses else { return }
        presentError(title: "Could Not Save File") { try saveCurrentDocumentAs(to: dest) }
    }

    private func makeSavePanel(name: String, dir: URL?) -> NSSavePanel {
        let panel = NSSavePanel(); panel.nameFieldStringValue = name; panel.directoryURL = dir
        panel.allowedContentTypes = Self.supportedContentTypes; panel.canCreateDirectories = true; return panel
    }

    func withSaveAsPanelAutosaveFence<Result>(for ses: DocumentSession, _ body: () -> Result) -> Result {
        let inserted = !registry[ses].isSaveAsPanelOpen; registry[ses].isSaveAsPanelOpen = true
        defer { if inserted { registry[ses].isSaveAsPanelOpen = false; if ses.isDirty { scheduleAutosave(for: ses) } } }
        return body()
    }

    func saveCurrentDocumentAs(to destURL: URL) throws {
        let ses = shownSession; guard let oldURL = sessionStateURL(for: ses) else { return }
        if windowState.missingFilePrompt?.fileURL.matchesPath(oldURL) == true {
            try saveDetachedCurrentDocument(to: destURL); return
        }
        try validateWorkspaceMutationRecoveryStoresLoaded(at: oldURL)
        if let err = saveBlockingError(for: ses, at: oldURL, requiresWriteAuthority: false,
                                       includesSaveAsPanel: false)
        { throw err }; let samePath = destURL.matchesPath(oldURL)
        var sameTarget = samePath
        if !samePath {
            let retID: WSFileID? = anchoredSessionFileBinding(for: ses)?.identity ?? {
                if case let .proven(pr)? = registry[ses].unanchoredOwnershipProof { return pr.identity }; return nil
            }()
            if let retID, let loc = try? FSLocation(fileURL: destURL),
               let insp = try? WorkspaceNoFollowFileInspector.inspectFileTarget(at: loc),
               case let .regular(destID) = insp.state, destID == retID
            {
                sameTarget = insp.canonicalLocation.fileURL.matchesPath(oldURL) || workspaceSaveCopyFileURLsMayAlias(
                    destURL, oldURL, parentIsCaseSensitive: insp.parentIsCaseSensitive
                )
            }
        }
        if sameTarget { try save(session: ses); return }; try saveShownSessionCopy(from: oldURL, to: destURL)
    }

    func dismissError() {
        windowState.presentedError = nil
    }

    func present(_ error: Error, title: String) {
        var show: (@MainActor () -> Void)?
        if let conflict = error as? WorkspaceRootOpenConflict {
            show = { if let win = conflict.target.window { KeyWindowRouter.shared.focus(win) } }
        }
        windowState.presentedError = UserVisibleError(title: title, message: errorMessage(for: error), showWindow: show)
    }

    func present(_ error: Error, title: String, for ses: DocumentSession, activatesWindow: Bool = false) {
        let vis = UserVisibleError(title: title, message: errorMessage(for: error)), router = KeyWindowRouter.shared
        let matching = registry.connectedWindows.filter { $0.shownSession === ses }
        if let shown = matching.first(where: { router.hasAttachedWindow($0) }) {
            shown.presentedError = vis; if activatesWindow { router.focus(shown) }; return
        }
        if activatesWindow, WorkspaceSceneReopener.shared.reopenShowing(vis) { return }
        let win = matching.first ?? (router.home(for: registry) ?? self).windowState
        win.presentedError = vis; if activatesWindow { router.focus(win) }
    }

    func presentOnHome(_ error: Error, title: String) {
        let vis = UserVisibleError(title: title, message: errorMessage(for: error)), router = KeyWindowRouter.shared
        if let home = router.home(for: registry), router.hasAttachedWindow(home) {
            home.windowState.presentedError = vis; router.focus(home.windowState); return
        }
        if WorkspaceSceneReopener.shared.reopenShowing(vis) { return }
        present(error, title: title); router.focus(windowState)
    }

    func refuseWindowFileOpenIfNeeded() throws {
        guard WindowOpenAdmission.admits(windowState) else { throw AppStateError.windowFileOpenRefused }
    }

    func refreshIndeterminateFileWriteReconciliation(for ses: DocumentSession) {
        let wins = registry.connectedWindows.filter { $0.shownSession === ses }, rec = registry[ses]
        guard rec.indeterminateWrite != nil, let ctx = rec.indeterminateWriteContext else {
            wins.forEach { $0.indeterminateFileWriteReconciliationPrompt = nil }; return
        }
        let dest = ctx.location.fileURL
        func setP(
            _ ex: ExternalChangePrompt?, _ ms: MissingFilePrompt?, _ ind: IndeterminateFileWriteReconciliationPrompt?
        ) {
            for win in wins {
                win.externalChangePrompt = ex; win.missingFilePrompt = ms
                win.indeterminateFileWriteReconciliationPrompt = ind
            }
        }
        let expose: (IndeterminateFileWriteReconciliationState) -> Void = {
            self.cancelAutosave(for: ses); setP(nil, nil, .init(fileURL: dest, state: $0))
        }
        switch WorkspaceNoFollowFileInspector.status(at: ctx.location) {
        case .regular:
            do {
                let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: ctx.location)
                cancelAutosave(for: ses); registry.setDetached(false, for: dest)
                registry.set(\.pendingExternalText, read.result.file.text, for: dest)
                let obs = ObservedRetainedFileVersion(location: ctx.location, result: read.result,
                                                      preparedImageAssetAuthority: read.preparedAuthority)
                registry.set(\.pendingExternalFileVersion, obs, for: dest)
                registry[dest].lastKnownDiskHash = Self.contentHash(read.result.file.text)
                registry[dest].lastKnownDiskModificationDate = nil; setP(ExternalChangePrompt(fileURL: dest), nil, nil)
            } catch { expose(.unreadable) }
        case .missing:
            registry.setDetached(true, for: dest); clearExternalChangeConflict(at: dest)
            registry[dest].lastKnownDiskHash = nil; registry[dest].lastKnownDiskModificationDate = nil
            registry.sessionPolicy.updateDirtyState(for: dest, isDirty: true)
            cancelAutosave(for: ses); setP(nil, MissingFilePrompt(fileURL: dest), nil)
        case .symbolicLink: expose(.symbolicLink)
        case .notRegularFile: expose(.notRegularFile)
        case .unreadable: expose(.unreadable)
        }
    }

    private func errorMessage(for error: Error) -> String {
        guard case let MarkdownFileStoreError.writeRequiresReconciliation(url, res) = error
        else { return error.localizedDescription }
        let base = "\(url.lastPathComponent) may already contain the new bytes and must be reconciled."
        return switch res.recoveryArtifact {
        case .none: base
        case let .retained(loc): "\(base) A recovery artifact was retained at \(loc.fileURL.path)."
        case let .removalIndeterminate(loc):
            "\(base) Removal of the recovery artifact at \(loc.fileURL.path) could not be confirmed."
        }
    }
}
