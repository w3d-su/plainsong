import EditorKitIOS
import Foundation
import MarkdownCore
import WorkspaceCore
import WorkspaceKitIOS

@MainActor struct IOSRecoveryRestoreCapture {
    let record: IOSRecoveryRecord, epoch: UInt64, session: DocumentSession?, identity: IOSDocumentIdentity?
    let bindingID: UUID?, editorGeneration: UInt64?, version: Int?, source: String?
    let location: IOSFileLocation?, grant: IOSWorkspaceGrant?, grantWasCurrent: Bool; let destinationID = UUID()

    var filename: String {
        let path = String(bytes: record.relativePathUTF8, encoding: .utf8) ?? ""
        let leaf = (WorkspaceRelativePath(spelling: path) != nil ? (path as NSString)
            .lastPathComponent : "") as NSString
        let ext = leaf.pathExtension.lowercased() == "mdx" ? "mdx" : "md"
        let bad = CharacterSet.controlCharacters.union(.init(charactersIn: "/\\:")); var stem = "", bytes = 0
        for ch in leaf.deletingPathExtension where !ch.unicodeScalars.contains(where: { bad.contains($0) }) {
            let cnt = String(ch).utf8.count; guard bytes + cnt <= 180 else { break }; stem.append(ch); bytes += cnt
        }
        stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        let pre = stem.isEmpty ? "Recovered" : "\(stem)-Recovered"
        return "\(pre)-\(destinationID.uuidString.prefix(8).lowercased()).\(ext)"
    }
}

extension IOSDocumentSceneController {
    func openPickedURL(_ url: URL, scope: IOSWorkspaceScope) async throws {
        try await waitForRecentTransition(preserving: nil); try beginTransition(); defer { finishTransition() }
        try await closeCurrent()
        let oldGr = currentGrant, gr = try await workspace.open(selectedURL: url, scope: scope)
        provisionalGrantID = gr.workspaceID; provisionalGrantInvalidated = false
        defer { provisionalGrantID = nil; provisionalGrantInvalidated = false }; let fresh: IOSWorkspaceSnapshot
        do {
            let sn = try await workspace.refresh(gr)
            guard !provisionalGrantInvalidated, sn.workspaceID == gr.workspaceID,
                  sn.accessGeneration == gr.accessGeneration else { throw IOSWorkspaceFailure.grantChanged }; fresh = sn
        } catch { _ = workspace.invalidate(gr.workspaceID); throw error }
        let apply = {
            if let oldGr, oldGr.workspaceID != gr.workspaceID { _ = self.workspace.invalidate(oldGr.workspaceID) }
            self.currentGrant = gr; self.grantIsCurrent = true; self.workspaceSnapshot = fresh
            self.unavailableReason = nil; self.publish()
        }
        let picked: IOSFileLocation?
        if scope == .singleFile {
            do { picked = try pickedDocumentLocation(for: url, in: fresh) } catch {
                if retainsPendingSelection(after: error, grant: gr, invalidated: provisionalGrantInvalidated) { apply()
                } else { _ = workspace.invalidate(gr.workspaceID) }; throw error
            }
        } else { picked = nil }
        guard !provisionalGrantInvalidated else {
            _ = workspace.invalidate(gr.workspaceID); throw IOSWorkspaceFailure.grantChanged
        }
        apply(); guard let loc = picked else { return }
        do { try await install(loc) } catch {
            if handle == nil, !retainsPendingSelection(after: error, grant: gr) { releaseCurrentGrant() }; throw error
        }
    }

    func openSelectedURL(_ url: URL, scope: IOSWorkspaceScope) async throws {
        try await waitForRecentTransition(preserving: currentGrant)
        guard scope == .singleFile, let loc = documentLocation(for: url) else {
            throw IOSDocumentFailure.access(.outsideGrant)
        }
        if let handle, Self.sameLocation(handle.location, loc) { return }
        try beginTransition(); defer { finishTransition() }; try await closeCurrent(); try await install(loc)
    }

    func createDocument(at parent: IOSFileLocation) async throws {
        let loc = try newDocumentLocation(in: parent); try beginTransition(); defer { finishTransition() }
        try await closeCurrent(); try await install(loc, initialText: "")
        if grantIsCurrent, let gr = currentGrant, let fresh = try? await workspace.refresh(gr),
           grantIsCurrent, gr.sameAs(currentGrant) { workspaceSnapshot = fresh }
    }

    func install(_ loc: IOSFileLocation, initialText: String? = nil) async throws {
        guard grantIsCurrent, let gr = currentGrant, loc.workspaceID == gr.workspaceID,
              loc.accessGeneration == gr.accessGeneration else { throw IOSWorkspaceFailure.grantChanged }
        guard case let .success(res) = admission.begin(documentID: .init(rawValue: UUID()))
        else { throw IOSDocumentFailure.unavailable }
        var adopted = false; defer { if !adopted { admission.end(res) } }
        let lease = try workspace.acquireLease(for: gr); isOpeningDocument = true; publish()
        defer { isOpeningDocument = false }; let opened: IOSDocumentHandle
        do {
            if let tx = initialText {
                opened = try await documents.create(at: loc, initialText: tx, lease: lease)
            } else { opened = try await documents.open(loc, lease: lease) }
        } catch { lease.release(); throw error }
        admission.end(res)
        guard case let .success(tk) = admission.begin(documentID: opened.identity) else {
            _ = try? await documents.close(opened.identity); throw IOSDocumentFailure.unavailable
        }
        ownedTicket = tk; adopted = true; handle = opened; let bid = UUID(); bindingID = bid
        let st = documents.state(for: opened.identity); lastEditorDirty = opened.session.isDirty
        lastEditorRevision = .init(documentID: opened.identity, version: opened.session.version)
        let canW = (st?.canWrite ?? false) && grantIsCurrent && !transitioning
        editor.attach(.init(bindingID: bid, identity: opened.identity, session: opened.session,
                            accessGeneration: st?.accessGeneration ?? loc.accessGeneration, canWrite: canW))
        updateEditorAccess(); renderedRevision = nil; requestRender(immediate: true); publish()
        guard grantIsCurrent, !lease.isReleased, gr.sameAs(currentGrant) else { throw IOSWorkspaceFailure.grantChanged }
    }

    func newDocumentLocation(in parent: IOSFileLocation) throws -> IOSFileLocation {
        guard grantIsCurrent, let gr = currentGrant, gr.scope == .directory,
              parent.workspaceID == gr.workspaceID, parent.accessGeneration == gr.accessGeneration
        else { throw IOSDocumentFailure.access(.outsideGrant) }
        let pPath = parent.fileURL.rawPath, flat = Self.flatten(workspaceSnapshot?.entries ?? [])
        let rootOK = parent.relativePath.isEmpty && pPath.utf8.elementsEqual(gr.rootURL.rawPath.utf8)
        let dirOK = flat.contains {
            guard case .directory = $0.kind, case .available(canWrite: true) = $0.availability else { return false }
            return Self.sameLocation($0.location, parent) && $0.location.fileURL.rawPath.utf8.elementsEqual(pPath.utf8)
        }
        guard rootOK || dirOK else { throw IOSDocumentFailure.access(.outsideGrant) }
        let used = Set(flat.map { Data($0.location.relativePath.utf8) })
        let ext = preferredNewDocumentExtension == "mdx" ? "mdx" : "md"
        for idx in 1 ... 1000 {
            let name = idx == 1 ? "Untitled.\(ext)" : "Untitled \(idx).\(ext)"
            let rel = parent.relativePath.isEmpty ? name : parent.relativePath + "/" + name
            guard WorkspaceRelativePath(spelling: rel) != nil else { throw IOSWorkspaceFailure.invalidPath }
            if used.contains(Data(rel.utf8)) { continue }
            var path = gr.rootURL.rawPath; if !path.hasSuffix("/") { path.append("/") }; path.append(rel)
            var comps = URLComponents(); comps.scheme = "file"; comps.path = path
            guard let url = comps.url else { throw IOSWorkspaceFailure.invalidPath }
            return .init(workspaceID: gr.workspaceID, accessGeneration: gr.accessGeneration, relativePath: rel,
                         fileURL: url, resourceID: nil)
        }
        throw IOSWorkspaceFailure.alreadyExists
    }

    func documentLocation(for url: URL) -> IOSFileLocation? {
        guard grantIsCurrent, let gr = currentGrant, let tree = workspaceSnapshot,
              tree.workspaceID == gr.workspaceID, tree.accessGeneration == gr.accessGeneration,
              let ent = Self.documentEntry(for: url, in: tree), case .available = ent.availability
        else { return nil }; return ent.location
    }

    static func documentEntry(for url: URL, in tree: IOSWorkspaceSnapshot) -> IOSWorkspaceEntry? {
        guard url.isFileURL else { return nil }; let tgt = url.rawPath
        return flatten(tree.entries).first {
            guard case .document = $0.kind, $0.location.fileURL.isFileURL else { return false }
            return $0.location.fileURL.rawPath.utf8.elementsEqual(tgt.utf8)
        }
    }

    static func flatten(_ entries: [IOSWorkspaceEntry]) -> [IOSWorkspaceEntry] {
        entries.flatMap { [$0] + flatten($0.children) }
    }

    static func sameLocation(_ lhs: IOSFileLocation, _ rhs: IOSFileLocation) -> Bool {
        lhs.workspaceID == rhs.workspaceID && lhs.accessGeneration == rhs.accessGeneration
            && lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
    }

    func pickedDocumentLocation(for url: URL, in tree: IOSWorkspaceSnapshot? = nil) throws -> IOSFileLocation {
        let cur: IOSWorkspaceSnapshot? = if grantIsCurrent, let gr = currentGrant, let ws = workspaceSnapshot,
                                            ws.workspaceID == gr.workspaceID, ws.accessGeneration == gr.accessGeneration
        { ws } else { nil }; guard let snap = tree ?? cur, let ent = Self.documentEntry(for: url, in: snap)
        else { throw IOSDocumentFailure.access(.unsupportedType) }
        switch ent.availability {
        case .available: return ent.location
        case .downloading: throw IOSDocumentFailure.access(.downloading)
        case .offline: throw IOSDocumentFailure.access(.offline)
        case .unavailable: throw IOSDocumentFailure.access(.unavailable)
        case .removed: throw IOSDocumentFailure.access(.notFound)
        }
    }

    func retainsPendingSelection(after error: Error, grant gr: IOSWorkspaceGrant, invalidated: Bool = false) -> Bool {
        let ws: IOSWorkspaceFailure? = if let doc = error as? IOSDocumentFailure, case let .access(why) = doc {
            why
        } else { error as? IOSWorkspaceFailure }
        guard ws == .downloading || ws == .offline, gr.scope == .singleFile, !invalidated else { return false }
        return currentGrant?.workspaceID == gr.workspaceID ? (grantIsCurrent && gr.sameAs(currentGrant)) : true
    }

    func shutdown(transitionWait: Duration = .seconds(2)) async -> Bool {
        if isDisposed { return true }; isShuttingDown = true; updateEditorAccess()
        let abort = { self.isShuttingDown = false; self.updateEditorAccess(); return false }
        let dl = ContinuousClock.now.advanced(by: transitionWait)
        while transitioning {
            let rem = ContinuousClock.now.duration(to: dl)
            guard rem > .zero else { let ok = abort(); publish(); return ok }
            let wid = UUID(), resume: @MainActor () -> Void = { [weak self] in
                if let idx = self?.transitionWaiters.firstIndex(where: { $0.id == wid }) {
                    self?.transitionWaiters.remove(at: idx).continuation.resume()
                }
            }
            let timer = Task { @MainActor in try? await Task.sleep(for: rem); resume() }
            await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    if !transitioning || Task.isCancelled { cont.resume(); return }
                    transitionWaiters.append((id: wid, continuation: cont))
                }
            } onCancel: { Task { @MainActor in resume() } }
            timer.cancel(); if transitioning, Task.isCancelled { return abort() }
        }
        _ = await documents.flushForBackground(); do { try await closeCurrent() } catch { return abort() }
        if let pd = pendingRecentNavigation {
            pendingRecentNavigation = nil; pd.continuation.resume(throwing: CancellationError())
        }
        releaseCurrentGrant(); renderTask?.cancel(); reloadRelay.detach(); documentObservation?.cancel()
        workspaceObservation?.cancel(); editorObservation?.cancel(); previewObservation?.cancel()
        preview.invalidate(); isDisposed = true; return true
    }

    func applyPreviewCheckbox(revision: IOSDocumentRevision, line: Int, checked: Bool) {
        guard !transitioning, grantIsCurrent, !isShuttingDown, let cap = editor.captureSnapshot(),
              cap.revision == revision, cap.bindingID == bindingID, cap.canWrite, !cap.hasMarkedText else { return }
        let src = cap.document.text
        guard let mk = MarkdownEditing.previewCheckboxStateRange(in: src, line: line),
              (src[mk] == "x" || src[mk] == "X") != checked else { return }
        let res = MarkdownEditResult(replacementRange: NSRange(mk, in: src),
                                     replacementString: checked ? "x" : " ", newSelection: cap.selection)
        let edit = IOSAuthorizedEdit(bindingID: cap.bindingID, baseRevision: cap.revision,
                                     selectionGeneration: cap.selectionGeneration,
                                     accessGeneration: cap.accessGeneration, result: res,
                                     undoActionName: "Toggle Checkbox")
        _ = editor.apply(edit)
    }

    func reviewVersions(_ identity: IOSDocumentIdentity) async throws -> IOSCloudVersionReview {
        try await withCloudStore(for: identity) { try await $0.reviewCloudVersions(for: identity) }
    }

    func chooseVersion(_ id: UUID, from review: IOSCloudVersionReview) async throws {
        guard let loc = handle?.location else { throw IOSDocumentFailure.documentChanged }
        try await withCloudStore(for: review.revision.documentID) { st in
            try await st.applyCloudVersion(id, from: review)
            do { try await closeCurrent(); try await install(loc) } catch {
                throw IOSCloudVersionReopenFailure(cause: error)
            }
        }
    }

    private func withCloudStore<T>(for id: IOSDocumentIdentity,
                                   _ body: (IOSUIDocumentStore) async throws -> T) async throws -> T
    {
        guard handle?.identity == id, let st = documents as? IOSUIDocumentStore else {
            throw IOSDocumentFailure.documentChanged
        }
        try beginTransition(); updateEditorAccess(); publish(); defer { finishTransition() }; return try await body(st)
    }

    func captureRecoveryRestore(_ record: IOSRecoveryRecord) throws -> IOSRecoveryRestoreCapture {
        guard !transitioning, !isShuttingDown, !isDisposed,
              editor.captureSnapshot()?.hasMarkedText != true else { throw IOSDocumentFailure.unavailable }
        let sn = editor.captureSnapshot()
        if let hd = handle, sn?.bindingID != bindingID || sn?.revision.documentID != hd.identity {
            throw IOSDocumentFailure.documentChanged
        }
        return .init(record: record, epoch: recoveryEpoch, session: handle?.session, identity: handle?.identity,
                     bindingID: bindingID, editorGeneration: handle == nil ? nil : sn?.accessGeneration,
                     version: handle?.session.version, source: handle?.session.text, location: handle?.location,
                     grant: currentGrant, grantWasCurrent: grantIsCurrent)
    }

    func restoreRecovery(_ cap: IOSRecoveryRestoreCapture, in folder: URL,
                         loadRecord: @MainActor (UUID) async throws -> IOSRecoveryRecord,
                         isCurrent: @MainActor () -> Bool) async throws
    {
        try validateRecoveryOrigin(cap, epoch: cap.epoch, afterClose: false, isCurrent: isCurrent)
        try beginTransition(); let ep = recoveryEpoch; updateEditorAccess(); defer { finishTransition() }
        func chk(_ afterClose: Bool) throws {
            try validateRecoveryOrigin(cap, epoch: ep, afterClose: afterClose, isCurrent: isCurrent)
        }
        func alive() throws {
            guard isCurrent(), recoveryEpoch == ep, !isShuttingDown, !isDisposed else {
                throw IOSDocumentFailure.documentChanged
            }
        }
        var dest: IOSWorkspaceGrant?, adopted = false
        defer { if !adopted, let dest { _ = workspace.invalidate(dest.workspaceID) } }
        let rec = try await loadRecord(cap.record.recordID); try chk(false)
        guard rec == cap.record, ExactSourceText.matches(rec.source, cap.record.source),
              ExactSourceText.matches(rec.baseline, cap.record.baseline) else { throw IOSDocumentFailure.sourceChanged }
        let gr = try await openDestinationFolder(folder); dest = gr; try chk(false)
        let tree = try await workspace.refresh(gr); try chk(false)
        guard tree.workspaceID == gr.workspaceID, tree.accessGeneration == gr.accessGeneration
        else { throw IOSWorkspaceFailure.grantChanged }
        let url = gr.rootURL.appendingPathComponent(cap.filename)
        let loc = IOSFileLocation(workspaceID: gr.workspaceID, accessGeneration: gr.accessGeneration,
                                  relativePath: cap.filename, fileURL: url, resourceID: nil)
        guard !Self.flatten(tree.entries)
            .contains(where: { $0.location.relativePath.utf8.elementsEqual(loc.relativePath.utf8) })
        else { throw IOSDocumentFailure.access(.alreadyExists) }
        try workspace.acquireLease(for: gr).release()
        try await closeCurrent(); try chk(true); try adoptCurrentGrant(gr, snapshot: tree); adopted = true
        do {
            try await install(loc, initialText: rec.source); try alive()
            do { try await refreshWorkspace() } catch { throw IOSRecoveryCreatedFileRefreshFailure(cause: error) }
            try alive()
        } catch {
            if handle == nil {
                releaseCurrentGrant()
                if cap.grant != nil || cap.identity != nil {
                    throw IOSRecoveryRestoreFailure(cause: error, previousDocumentClosed: cap.identity != nil)
                }
            }
            throw error
        }
    }

    private func validateRecoveryOrigin(_ cap: IOSRecoveryRestoreCapture, epoch ep: UInt64,
                                        afterClose: Bool, isCurrent: @MainActor () -> Bool) throws
    {
        guard isCurrent(), recoveryEpoch == ep, !isShuttingDown, !isDisposed else {
            throw IOSDocumentFailure.documentChanged
        }
        if let ses = cap.session {
            guard ses.version == cap.version, cap.source.map({ ExactSourceText.matches(ses.text, $0) }) == true
            else { throw IOSDocumentFailure.sourceChanged }
        }
        if afterClose {
            guard handle == nil, bindingID == nil, ownedTicket == nil, admission.active == nil
            else { throw IOSDocumentFailure.documentChanged }
        } else {
            guard handle?.identity == cap.identity, bindingID == cap.bindingID,
                  handle?.session === cap.session else { throw IOSDocumentFailure.documentChanged }
            if let id = cap.identity {
                let sn = editor.captureSnapshot()
                guard sn?.bindingID == cap.bindingID, sn?.revision.documentID == id,
                      sn?.revision.version == cap.version,
                      sn?.accessGeneration == cap.editorGeneration else { throw IOSDocumentFailure.documentChanged }
            }
            if let loc = cap.location, let cur = handle?.location, !Self.sameLocation(loc, cur) {
                throw IOSDocumentFailure.documentChanged
            }
        }
        guard grantIsCurrent == cap.grantWasCurrent,
              (currentGrant == nil && cap.grant == nil) || currentGrant?.sameRoot(cap.grant) == true
        else { throw IOSWorkspaceFailure.grantChanged }
    }
}
