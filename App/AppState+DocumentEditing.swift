import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor extension AppState {
    func replaceDocumentText(_ newText: String) {
        replaceDocumentText(newText, in: shownSession)
    }

    func replaceDocumentText(_ newText: String, in ses: DocumentSession) {
        guard ses === shownSession, !isExternalSourceMutationFenced(for: ses),
              !ExactSourceText.matches(newText, ses.text) else { return }
        applyDocumentText(newText, to: ses)
    }

    func applyDocumentText(_ newText: String, to ses: DocumentSession) {
        let prev = ses.version; ses.replaceText(newText, refreshStatistics: false)
        scheduleTextSideEffects(for: ses, refreshSearch: ses.version != prev)
    }

    func applyAuthorizedEditorText(_ newText: String, to ses: DocumentSession) {
        let prev = ses.version; ses.replaceTextFromAuthorizedEditor(newText, refreshStatistics: false)
        scheduleTextSideEffects(for: ses, refreshSearch: ses.version != prev)
    }

    private func scheduleTextSideEffects(for ses: DocumentSession, refreshSearch: Bool) {
        if let url = sessionStateURL(for: ses) {
            registry.sessionPolicy.updateDirtyState(for: url, isDirty: ses.isDirty)
        }
        scheduleWorkspaceMutationTextRecovery(for: ses); ses.scheduleStatisticsRefreshAfterEdit()
        var facades = KeyWindowRouter.shared.facades(in: registry)
        if !facades.contains(where: { $0 === self }) { facades.insert(self, at: 0) }
        if ses === shownSession { scheduleAutosave() } else { scheduleAutosave(for: ses) }
        for fac in facades where fac.shownSession === ses {
            fac.scheduleCompletionWorkspaceRefresh(debounceNanoseconds: 250_000_000); fac
                .notifyEditorFindDocumentDidChange()
        }
        guard refreshSearch else { return }
        for fac in facades {
            fac.cancelPendingEditorNavigationIfNeeded(targeting: ses)
            fac.restartActiveWorkspaceSearchAfterRelevantEdit(in: ses)
        }
    }

    func setTaskCheckbox(line: Int, checked: Bool, version: Int, in ses: DocumentSession) {
        guard ses === shownSession, version == ses.version else { return }; var text = ses.text
        guard let range = MarkdownEditing.previewCheckboxStateRange(in: text, line: line),
              (text[range] == "x" || text[range] == "X") != checked else { return }
        text.replaceSubrange(range, with: checked ? "x" : " "); replaceDocumentText(text)
    }

    func openPreviewLink(_ href: String) {
        guard let base = shownSession.fileURL?.deletingLastPathComponent(),
              let path = Self.previewLinkRelativePath(href) else { return }
        let url = URL(fileURLWithPath: path, relativeTo: base).standardizedFileURL
        guard FileKind(url: url) != nil else { return }
        if let wsURL = workspaceRootURL.flatMap({ Self.workspaceFileURL(for: url, under: $0) }) {
            openWorkspaceFile(wsURL)
        } else if workspaceRootURL == nil || FileManager.default.isReadableFile(atPath: url.path) {
            openExternalFile(url)
        } else {
            let missing = access(url.path, F_OK) != 0 && (errno == ENOENT || errno == ENOTDIR)
            let code: CocoaError.Code = missing ? .fileReadNoSuchFile : .fileReadNoPermission
            present(CocoaError(code, userInfo: [NSFilePathErrorKey: url.path]), title: "Could Not Open File")
        }
    }

    static func workspaceFileURL(for url: URL, under rootURL: URL) -> URL? {
        guard isDescendant(url, of: rootURL),
              let rel = try? WorkspaceRootContainment.relativePath(for: url, rootURL: rootURL) else { return nil }
        return rootURL.appendingPathComponent(rel, isDirectory: false)
    }

    static func previewLinkRelativePath(_ href: String) -> String? {
        let enc = href[..<(href.firstIndex { $0 == "#" || $0 == "?" } ?? href.endIndex)]
        guard !enc.isEmpty, !enc.hasPrefix("/"), !enc.hasPrefix("\\") else { return nil }
        if let colon = enc.firstIndex(of: ":"), !enc[..<colon].contains("/") { return nil }
        guard let dec = enc.removingPercentEncoding, !dec.isEmpty, !dec.hasPrefix("/"),
              !dec.contains("\0") else { return nil }
        return dec
    }

    var activeEditorDocumentIdentity: EditorDocID? {
        editorDocumentIdentity(for: shownSession)
    }

    func editorDocumentIdentity(for ses: DocumentSession) -> EditorDocID? {
        sessionStateURL(for: ses).map { EditorDocID(rawValue: $0.absoluteString) }
    }

    static func editorDocumentIdentity(for url: URL) -> EditorDocID {
        EditorDocID(rawValue: url.absoluteString)
    }

    static func editorDocumentIdentity(forCanonicalURL url: URL)
        -> EditorDocID
    {
        EditorDocID(rawValue: url.absoluteString)
    }

    var editorNavigationGeneration: UInt64 {
        get { windowState.editorNavigationChannel.generation }
        set { windowState.editorNavigationChannel.generation = newValue }
    }

    func cancelPendingWorkspaceSearchNavigationIfNeeded(file: StaticString = #fileID, line: UInt = #line) {
        guard case let .navigate(req)? = windowState.editorNavigationCommand,
              req.id == windowState.editorNavigationChannel.lastWorkspaceSearchNavigationID else { return }
        cancelPendingEditorNavigationIfNeeded(file: file, line: line)
    }

    func publishEditorNavigationCommand(
        _ cmd: EditorNavigationCommand?,
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        #if DEBUG
            let ch = windowState.editorNavigationChannel, prev = String(describing: windowState.editorNavigationCommand)
            ch.writeHistory.append("\(file):\(line) previous=\(prev) next=\(String(describing: cmd))")
            if ch.writeHistory.count > 24 { ch.writeHistory.removeFirst(ch.writeHistory.count - 24) }
        #endif
        windowState.editorNavigationCommand = cmd
    }

    func cancelPendingEditorNavigationIfNeeded(force: Bool = false, file: StaticString = #fileID, line: UInt = #line) {
        if !force { guard case .navigate? = windowState.editorNavigationCommand else { return } }
        publishEditorNavigationCommand(.cancel(id: advanceEditorNavigationGeneration()), file: file, line: line)
    }

    func cancelPendingEditorNavigationIfNeeded(
        targeting ses: DocumentSession, file: StaticString = #fileID, line: UInt = #line
    ) {
        guard case let .navigate(req)? = windowState.editorNavigationCommand,
              let id = editorDocumentIdentity(for: ses), req.documentIdentity == id else { return }
        publishEditorNavigationCommand(.cancel(id: advanceEditorNavigationGeneration()), file: file, line: line)
    }

    func issueWorkspaceSearchEditorNavigation(
        documentIdentity: EditorDocID, selection: NSRange, shouldFocusEditor: Bool = true
    ) {
        let id = advanceEditorNavigationGeneration()
        windowState.editorNavigationChannel.lastWorkspaceSearchNavigationID = id
        let req = EditorNavigationRequest(
            id: id, documentIdentity: documentIdentity, selection: selection, shouldFocusEditor: shouldFocusEditor
        )
        publishEditorNavigationCommand(.navigate(req))
    }

    @discardableResult func advanceEditorNavigationGeneration() -> UInt64 {
        precondition(editorNavigationGeneration < .max, "Editor navigation generation exhausted")
        editorNavigationGeneration += 1; return editorNavigationGeneration
    }

    @discardableResult func activateWorkspaceSearchResult(
        context: WorkspaceSearchContext, fileResult: WorkspaceSearchFileResult, match: TextSearchMatch
    ) -> Bool {
        let rctx = workspaceRootContext
        guard isActiveWorkspaceSearchContext(context),
              let stored = windowState.workspaceSearchState.fileResults.first(where: {
                  ExactSourceText.matches($0.relativePath, fileResult.relativePath)
              }), stored == fileResult, stored.matches.contains(match), match.range.fits(inUTF16Length: .max),
              let rootAuth = rctx.workspaceSearchRootAuthority,
              rctx.workspaceInstalledCaptureGeneration == rctx.workspaceGeneration, let tree = workspaceTree,
              let node = firstNode(in: tree.root, relativePath: fileResult.relativePath), node.isEditableMarkdown,
              !hasConflictID(in: tree.root, id: node.id, rel: fileResult.relativePath, exp: node.mutationExpectation),
              let auth = fileResult.fileAuthority, auth.location.rootAuthority == rootAuth,
              ExactSourceText.matches(auth.location.relativePath, fileResult.relativePath) else { return false }
        do {
            guard let act = try prepareSearchActivation(
                loc: auth.location, id: auth.identity, nodeID: node.id, fileResult: fileResult, match: match
            ) else { return false }
            try windowState.workspaceSearchPostActivationHook?(); cancelPendingEditorNavigationIfNeeded(force: true)
            guard commitSearchActivation(act) else { return false }
            notifyEditorFindWorkspaceSearchWillNavigate(to: match.range)
            issueWorkspaceSearchEditorNavigation(documentIdentity: act.docID, selection: match.range); return true
        } catch { present(error, title: "Could Not Open Search Result"); return false }
    }

    private func prepareSearchActivation(
        loc: FSLocation, id: WSFileID, nodeID: WorkspaceFileNode.ID,
        fileResult: WorkspaceSearchFileResult, match: TextSearchMatch
    ) throws -> PrepSearch? {
        let read = try prepareEditorImageAssetDocumentRead(fileStore: registry.fileStore, at: loc, expecting: id)
        let anc = try prepareAnchoredFileSessionActivation(
            file: read.result.file, at: loc, metadata: read.result.metadata,
            sha256Digest: read.result.sha256Digest, preparedImageAssetAuthority: read.preparedAuthority
        )
        var retire = false; if case .retired = anc.source { retire = true }
        defer { if retire { finishRetiredEditorDocumentSessionIfPossible(for: anc.session) } }
        guard anc.binding.identity == id, reconcileSearchOwnership(anc, expected: id) else { return nil }
        let useLoaded: Bool
        if case .loaded = anc.source { useLoaded = true } else {
            let ses = anc.session, ur = registry[anc.canonicalURL], sr = registry[ses]
            useLoaded = !ses.isDirty && !hasPendingEditorSource(for: ses) && ur.pendingExternalText == nil
                && ur.pendingExternalFileVersion == nil && !ur.isDetached
                && sr.indeterminateWrite == nil && !sr.hasIndeterminateMutation
        }
        let text = useLoaded ? anc.file.text : anc.session.text, fp = WorkspaceSearchContentFingerprint(text: text)
        guard fp.sha256Digest == fileResult.contentFingerprint.sha256Digest,
              fp.utf8ByteCount == fileResult.contentFingerprint.utf8ByteCount,
              match.range.fits(inUTF16Length: text.utf16.count) else { return nil }
        retire = false
        return PrepSearch(nodeID: nodeID, anc: anc, docID: EditorDocID(rawValue: loc.fileURL.absoluteString))
    }

    private func reconcileSearchOwnership(_ anc: PreparedAnchoredFileSessionActivation, expected: WSFileID) -> Bool {
        let ses = anc.session, url = anc.canonicalURL
        if hasConflictingPhysicalSessionOwnership(expected, excluding: ses) {
            if case .loaded = anc.source {} else {
                markSessionDetachedFromMissingFile(ses, url: url)
                supersedeExternalWorkAfterWorkspaceSearchObservation(for: ses, canonicalURL: url)
            }
            return false
        }
        if case .loaded = anc.source { return true }
        supersedeExternalWorkAfterWorkspaceSearchObservation(for: ses, canonicalURL: url)
        let obs = ObservedRetainedFileVersion(
            location: anc.binding.location, file: anc.file,
            identity: anc.binding.identity, sha256Digest: anc.binding.sha256Digest
        )
        guard reconcileObservedRetainedFileVersion(obs, for: ses, canonicalURL: url) else { return false }
        adoptAnchoredFileBinding(anc.binding, for: ses, preparedImageAssetAuthority: anc.preparedImageAssetAuthority)
        return true
    }

    private func commitSearchActivation(_ act: PrepSearch) -> Bool {
        let prep = act.anc, ses = prep.session, url = prep.canonicalURL
        var reactivated = false, restart = false
        if case let .retired(retURL) = prep.source {
            guard registry[retURL].retiredSession?.session === ses else {
                assertionFailure("Prepared retired search activation changed before commit"); return false
            }
            reactivated = true; restart = registry[ses].externalDiskInspectionTask != nil
            _ = advanceSessionLifecycle(for: ses)
        }
        if ses !== shownSession { moveCurrentAutosaveToBackground(for: shownSession) }
        registry.setWarmSession(ses, at: url)
        if case .loaded = prep.source {
            ses.reset(text: prep.file.text, url: url, fileKind: prep.file.fileKind, isDirty: false)
            clearExternalChangeConflict(at: url); registry.setDetached(false, for: url)
            adoptAnchoredFileBinding(
                prep.binding,
                for: ses,
                preparedImageAssetAuthority: prep.preparedImageAssetAuthority
            )
            recordKnownSessionDiskText(prep.file.text, for: ses, canonicalURL: url)
        }
        if ses !== shownSession { setCurrentDocument(ses, synchronizingWorkspaceTree: false) }
        handleSessionAccess(url: url, isDirty: ses.isDirty); if reactivated { restoreRecoveryPrompt(for: ses) }
        if restart || registry[url].deferredExternalResolution != nil {
            handleExternalChange(for: ses, advancingDiskEvent: false)
        }
        if reactivated { finishRetiredEditorDocumentSessionIfPossible(for: ses) }
        if var tree = workspaceTree {
            tree.selectNode(id: act.nodeID); workspaceTree = tree
        }; return true
    }

    private func hasConflictID(
        in node: WorkspaceFileNode, id: WorkspaceFileNode.ID, rel: String, exp: WorkspaceItemMutationExpectation?
    ) -> Bool {
        if !ExactSourceText.matches(node.relativePath, rel),
           node.id == id || (exp != nil && node.mutationExpectation == exp) { return true }
        return node.children.contains { hasConflictID(in: $0, id: id, rel: rel, exp: exp) }
    }
}

@MainActor private struct PrepSearch {
    let nodeID: WorkspaceFileNode.ID, anc: PreparedAnchoredFileSessionActivation, docID: EditorDocID
}
