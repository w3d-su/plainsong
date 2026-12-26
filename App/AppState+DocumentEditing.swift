import EditorKit
import Foundation
import MarkdownCore
import WorkspaceKit

@MainActor
extension AppState {
    func replaceDocumentText(_ newText: String) {
        replaceDocumentText(newText, in: shownSession)
    }

    func replaceDocumentText(_ newText: String, in session: DocumentSession) {
        guard session === shownSession, !isExternalSourceMutationFenced(for: session),
              !ExactSourceText.matches(newText, session.text)
        else { return }
        applyDocumentText(newText, to: session)
    }

    func applyDocumentText(_ newText: String, to session: DocumentSession) {
        let prev = session.version
        session.replaceText(newText, refreshStatistics: false)
        scheduleDocumentTextSideEffects(for: session, shouldRefreshWorkspaceSearch: session.version != prev)
    }

    func applyAuthorizedEditorText(_ newText: String, to session: DocumentSession) {
        let prev = session.version
        session.replaceTextFromAuthorizedEditor(newText, refreshStatistics: false)
        scheduleDocumentTextSideEffects(for: session, shouldRefreshWorkspaceSearch: session.version != prev)
    }

    private func scheduleDocumentTextSideEffects(for session: DocumentSession, shouldRefreshWorkspaceSearch: Bool) {
        if let url = sessionStateURL(for: session) { registry.sessionPolicy.updateDirtyState(
            for: url,
            isDirty: session.isDirty
        )
        }
        scheduleWorkspaceMutationTextRecovery(for: session)
        session.scheduleStatisticsRefreshAfterEdit()
        var facades = KeyWindowRouter.shared.facades(in: registry)
        if !facades.contains(where: { $0 === self }) { facades.insert(self, at: 0) }
        if session === shownSession { scheduleAutosave() } else { scheduleAutosave(for: session) }
        for facade in facades where facade.shownSession === session {
            facade.scheduleCompletionWorkspaceRefresh(debounceNanoseconds: 250_000_000)
            facade.notifyEditorFindDocumentDidChange()
        }
        if shouldRefreshWorkspaceSearch {
            for facade in facades {
                facade.cancelPendingEditorNavigationIfNeeded(targeting: session)
                facade.restartActiveWorkspaceSearchAfterRelevantEdit(in: session)
            }
        }
    }

    func setTaskCheckbox(line: Int, checked: Bool, version: Int, in session: DocumentSession) {
        guard session === shownSession, version == session.version else { return }
        var updated = session.text
        guard let range = MarkdownEditing.previewCheckboxStateRange(in: updated, line: line) else { return }
        let current = updated[range] == "x" || updated[range] == "X"
        guard current != checked else { return }
        updated.replaceSubrange(range, with: checked ? "x" : " ")
        replaceDocumentText(updated)
    }

    func openPreviewLink(_ href: String) {
        guard let baseURL = shownSession.fileURL?.deletingLastPathComponent(),
              let path = Self.previewLinkRelativePath(href)
        else { return }
        let url = URL(fileURLWithPath: path, relativeTo: baseURL).standardizedFileURL
        guard FileKind(url: url) != nil else { return }
        if let workspaceURL = workspaceRootURL.flatMap({ Self.workspaceFileURL(for: url, under: $0) }) {
            openWorkspaceFile(workspaceURL)
        } else {
            guard workspaceRootURL == nil || FileManager.default.isReadableFile(atPath: url.path) else {
                let isMissing = access(url.path, F_OK) != 0 && (errno == ENOENT || errno == ENOTDIR)
                present(
                    CocoaError(
                        isMissing ? .fileReadNoSuchFile : .fileReadNoPermission,
                        userInfo: [NSFilePathErrorKey: url.path]
                    ),
                    title: "Could Not Open File"
                )
                return
            }
            openExternalFile(url)
        }
    }

    static func workspaceFileURL(for url: URL, under rootURL: URL) -> URL? {
        guard isDescendant(url, of: rootURL),
              let rel = try? WorkspaceRootContainment.relativePath(for: url, rootURL: rootURL)
        else { return nil }
        return rootURL.appendingPathComponent(rel, isDirectory: false)
    }

    static func previewLinkRelativePath(_ href: String) -> String? {
        let pathEnd = href.firstIndex { $0 == "#" || $0 == "?" } ?? href.endIndex
        let encoded = href[..<pathEnd]
        guard !encoded.isEmpty, !encoded.hasPrefix("/"), !encoded.hasPrefix("\\") else { return nil }
        if let colon = encoded.firstIndex(of: ":"), !encoded[..<colon].contains("/") { return nil }
        guard let decoded = encoded.removingPercentEncoding,
              !decoded.isEmpty, !decoded.hasPrefix("/"), !decoded.contains("\0")
        else { return nil }
        return decoded
    }

    var activeEditorDocumentIdentity: EditorDocumentIdentity? {
        editorDocumentIdentity(for: shownSession)
    }

    func editorDocumentIdentity(for session: DocumentSession) -> EditorDocumentIdentity? {
        sessionStateURL(for: session).map { EditorDocumentIdentity(rawValue: $0.absoluteString) }
    }

    static func editorDocumentIdentity(for url: URL)
        -> EditorDocumentIdentity
    {
        EditorDocumentIdentity(rawValue: url.absoluteString)
    }

    static func editorDocumentIdentity(forCanonicalURL url: URL)
        -> EditorDocumentIdentity
    {
        EditorDocumentIdentity(rawValue: url.absoluteString)
    }

    var editorNavigationGeneration: UInt64 {
        get { windowState.editorNavigationChannel.generation }
        set { windowState.editorNavigationChannel.generation = newValue }
    }

    func cancelPendingWorkspaceSearchNavigationIfNeeded(file: StaticString = #fileID, line: UInt = #line) {
        guard case let .navigate(req)? = windowState.editorNavigationCommand,
              req.id == windowState.editorNavigationChannel.lastWorkspaceSearchNavigationID
        else { return }
        cancelPendingEditorNavigationIfNeeded(file: file, line: line)
    }

    func publishEditorNavigationCommand(
        _ command: EditorNavigationCommand?,
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        #if DEBUG
            let prev = String(describing: windowState.editorNavigationCommand)
            windowState.editorNavigationChannel.writeHistory.append(
                "\(file):\(line) previous=\(prev) next=\(String(describing: command))"
            )
            if windowState.editorNavigationChannel.writeHistory.count > 24 {
                windowState.editorNavigationChannel.writeHistory
                    .removeFirst(windowState.editorNavigationChannel.writeHistory.count - 24)
            }
        #endif
        windowState.editorNavigationCommand = command
    }

    func cancelPendingEditorNavigationIfNeeded(force: Bool = false, file: StaticString = #fileID, line: UInt = #line) {
        if !force { guard case .navigate? = windowState.editorNavigationCommand else { return } }
        publishEditorNavigationCommand(.cancel(id: advanceEditorNavigationGeneration()), file: file, line: line)
    }

    func cancelPendingEditorNavigationIfNeeded(
        targeting session: DocumentSession,
        file: StaticString = #fileID,
        line: UInt = #line
    ) {
        guard case let .navigate(req)? = windowState.editorNavigationCommand,
              let id = editorDocumentIdentity(for: session), req.documentIdentity == id
        else { return }
        publishEditorNavigationCommand(.cancel(id: advanceEditorNavigationGeneration()), file: file, line: line)
    }

    func issueWorkspaceSearchEditorNavigation(
        documentIdentity: EditorDocumentIdentity, selection: NSRange, shouldFocusEditor: Bool = true
    ) {
        let id = advanceEditorNavigationGeneration()
        windowState.editorNavigationChannel.lastWorkspaceSearchNavigationID = id
        publishEditorNavigationCommand(.navigate(EditorNavigationRequest(
            id: id, documentIdentity: documentIdentity, selection: selection, shouldFocusEditor: shouldFocusEditor
        )))
    }

    @discardableResult
    func advanceEditorNavigationGeneration() -> UInt64 {
        precondition(editorNavigationGeneration < .max, "Editor navigation generation exhausted")
        editorNavigationGeneration += 1
        return editorNavigationGeneration
    }

    @discardableResult
    func activateWorkspaceSearchResult(
        context: WorkspaceSearchContext, fileResult: WorkspaceSearchFileResult, match: TextSearchMatch
    ) -> Bool {
        guard isAcceptedWorkspaceSearchActivation(context: context, fileResult: fileResult, match: match),
              let target = workspaceSearchActivationTarget(fileResult: fileResult, match: match)
        else { return false }
        do {
            guard let activation = try prepareWorkspaceSearchActivation(target, fileResult: fileResult, match: match)
            else {
                return false
            }
            try windowState.workspaceSearchPostActivationHook?()
            cancelPendingEditorNavigationIfNeeded(force: true)
            guard commitWorkspaceSearchActivation(activation) else { return false }
            notifyEditorFindWorkspaceSearchWillNavigate(to: match.range)
            issueWorkspaceSearchEditorNavigation(documentIdentity: activation.documentIdentity, selection: match.range)
            return true
        } catch {
            present(error, title: "Could Not Open Search Result")
            return false
        }
    }

    // swiftlint:disable:next function_body_length
    private func prepareWorkspaceSearchActivation(
        _ target: WorkspaceSearchActivationTarget, fileResult: WorkspaceSearchFileResult, match: TextSearchMatch
    ) throws -> PreparedWorkspaceSearchActivation? {
        guard workspaceTree != nil, let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration,
              let fileAuthority = fileResult.fileAuthority,
              fileAuthority.location.rootAuthority == rootAuthority,
              fileAuthority.location == target.location, fileAuthority.identity == target.expectedIdentity,
              ExactSourceText.matches(fileAuthority.location.relativePath, fileResult.relativePath)
        else { return nil }

        let preparedRead = try prepareEditorImageAssetDocumentRead(
            fileStore: registry.fileStore, at: target.location, expecting: target.expectedIdentity
        )
        let readResult = preparedRead.result
        let anchored = try prepareAnchoredFileSessionActivation(
            file: readResult.file, at: target.location, metadata: readResult.metadata,
            sha256Digest: readResult.sha256Digest, preparedImageAssetAuthority: preparedRead.preparedAuthority
        )
        var shouldFinishRetired = { if case .retired = anchored.source { return true }; return false }()
        defer { if shouldFinishRetired { finishRetiredEditorDocumentSessionIfPossible(for: anchored.session) } }
        guard anchored.binding.identity == target.expectedIdentity else { return nil }
        if hasConflictingPhysicalSessionOwnership(target.expectedIdentity, excluding: anchored.session) {
            if case .loaded = anchored.source {} else {
                markSessionDetachedFromMissingFile(anchored.session, url: anchored.canonicalURL)
                supersedeExternalWorkAfterWorkspaceSearchObservation(
                    for: anchored.session,
                    canonicalURL: anchored.canonicalURL
                )
            }
            return nil
        }
        if case .loaded = anchored.source {} else {
            supersedeExternalWorkAfterWorkspaceSearchObservation(
                for: anchored.session,
                canonicalURL: anchored.canonicalURL
            )
            let observation = ObservedRetainedFileVersion(
                location: anchored.binding.location, file: anchored.file,
                identity: anchored.binding.identity, sha256Digest: anchored.binding.sha256Digest
            )
            guard reconcileObservedRetainedFileVersion(
                observation,
                for: anchored.session,
                canonicalURL: anchored.canonicalURL
            ) else {
                return nil
            }
            adoptAnchoredFileBinding(
                anchored.binding, for: anchored.session,
                preparedImageAssetAuthority: anchored.preparedImageAssetAuthority
            )
        }
        let preparedText = workspaceSearchActivationUsesLoadedSource(anchored) ? anchored.file.text : anchored.session
            .text
        let fp = WorkspaceSearchContentFingerprint(text: preparedText)
        guard fp.sha256Digest == fileResult.contentFingerprint.sha256Digest,
              fp.utf8ByteCount == fileResult.contentFingerprint.utf8ByteCount,
              match.range.fits(inUTF16Length: preparedText.utf16.count)
        else { return nil }
        shouldFinishRetired = false
        return PreparedWorkspaceSearchActivation(
            nodeID: target.nodeID, anchoredActivation: anchored,
            documentIdentity: EditorDocumentIdentity(rawValue: target.location.fileURL.absoluteString)
        )
    }

    @discardableResult
    private func commitWorkspaceSearchActivation(_ activation: PreparedWorkspaceSearchActivation) -> Bool {
        let prepared = activation.anchoredActivation
        let session = prepared.session
        let canonicalURL = prepared.canonicalURL
        var reactivated = false
        var shouldRestart = false
        if case let .retired(retiredURL) = prepared.source {
            guard let retirement = registry.table[url: retiredURL].retiredSession, retirement.session === session else {
                assertionFailure("Prepared retired search activation changed before commit"); return false
            }
            reactivated = true
            shouldRestart = registry.table[session: ObjectIdentifier(session)].externalDiskInspectionTask != nil
            _ = advanceSessionLifecycle(for: session)
        }
        if session !== shownSession { moveCurrentAutosaveToBackground(for: shownSession) }
        registry.setWarmSession(session, at: canonicalURL)
        if case .loaded = prepared.source {
            session.reset(text: prepared.file.text, url: canonicalURL, fileKind: prepared.file.fileKind, isDirty: false)
            clearExternalChangeConflict(at: canonicalURL)
            registry.setDetached(false, for: canonicalURL)
            adoptAnchoredFileBinding(
                prepared.binding, for: session, preparedImageAssetAuthority: prepared.preparedImageAssetAuthority
            )
            recordKnownSessionDiskText(prepared.file.text, for: session, canonicalURL: canonicalURL)
        }
        if session !== shownSession { setCurrentDocument(session, synchronizingWorkspaceTree: false) }
        handleSessionAccess(url: canonicalURL, isDirty: session.isDirty)
        if reactivated { restoreRecoveryPrompt(for: session) }
        if shouldRestart || registry.table[url: canonicalURL].deferredExternalResolution != nil {
            handleExternalChange(for: session, advancingDiskEvent: false)
        }
        if reactivated { finishRetiredEditorDocumentSessionIfPossible(for: session) }
        if var tree = workspaceTree {
            tree.selectNode(id: activation.nodeID); workspaceTree = tree
        }
        return true
    }

    private func isAcceptedWorkspaceSearchActivation(
        context: WorkspaceSearchContext, fileResult: WorkspaceSearchFileResult, match: TextSearchMatch
    ) -> Bool {
        guard isActiveWorkspaceSearchContext(context),
              let stored = windowState.workspaceSearchState.fileResults.first(where: { ExactSourceText.matches(
                  $0.relativePath,
                  fileResult.relativePath
              ) })
        else { return false }
        return stored == fileResult && stored.matches.contains(match)
    }

    private func workspaceSearchActivationTarget(
        fileResult: WorkspaceSearchFileResult, match: TextSearchMatch
    ) -> WorkspaceSearchActivationTarget? {
        guard match.range.fits(inUTF16Length: .max),
              let rootAuthority = workspaceRootContext.workspaceSearchRootAuthority,
              workspaceRootContext.workspaceInstalledCaptureGeneration == workspaceRootContext.workspaceGeneration,
              let tree = workspaceTree, let node = firstNode(in: tree.root, relativePath: fileResult.relativePath),
              node.isEditableMarkdown,
              !hasConflictingWorkspaceTreeIdentity(
                  in: tree.root, nodeID: node.id, expectedRelativePath: fileResult.relativePath,
                  expectedMutationExpectation: node.mutationExpectation
              ),
              let auth = fileResult.fileAuthority, auth.location.rootAuthority == rootAuthority,
              ExactSourceText.matches(auth.location.relativePath, fileResult.relativePath)
        else { return nil }
        return WorkspaceSearchActivationTarget(
            location: auth.location, expectedIdentity: auth.identity, nodeID: node.id
        )
    }

    private func workspaceSearchActivationUsesLoadedSource(_ activation: PreparedAnchoredFileSessionActivation)
        -> Bool
    {
        if case .loaded = activation.source { return true }
        let session = activation.session
        let id = ObjectIdentifier(session)
        let urlRecord = registry.table[url: activation.canonicalURL]
        let sessionRecord = registry.table[session: id]
        return !session.isDirty && !hasPendingEditorSource(for: session)
            && urlRecord.pendingExternalText == nil && urlRecord.pendingExternalFileVersion == nil
            && !urlRecord.isDetached && sessionRecord.indeterminateWrite == nil
            && !sessionRecord.hasIndeterminateMutation
    }

    private func hasConflictingWorkspaceTreeIdentity(
        in node: WorkspaceFileNode, nodeID: WorkspaceFileNode.ID,
        expectedRelativePath: String, expectedMutationExpectation: WorkspaceItemMutationExpectation?
    ) -> Bool {
        if !ExactSourceText.matches(node.relativePath, expectedRelativePath),
           node
               .id == nodeID ||
               (expectedMutationExpectation != nil && node.mutationExpectation == expectedMutationExpectation)
        { return true }
        return node.children.contains {
            hasConflictingWorkspaceTreeIdentity(
                in: $0, nodeID: nodeID, expectedRelativePath: expectedRelativePath,
                expectedMutationExpectation: expectedMutationExpectation
            )
        }
    }
}

@MainActor
private struct PreparedWorkspaceSearchActivation {
    let nodeID: WorkspaceFileNode.ID
    let anchoredActivation: PreparedAnchoredFileSessionActivation
    let documentIdentity: EditorDocumentIdentity
}

private struct WorkspaceSearchActivationTarget {
    let location: WorkspaceFileSystemLocation
    let expectedIdentity: WorkspaceFileSystemIdentity
    let nodeID: WorkspaceFileNode.ID
}
