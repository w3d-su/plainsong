import EditorKitIOS
import Foundation
import MarkdownCore

extension IOSAuthoringController {
    func setFindQuery(_ text: String, using editor: any IOSSourceEditorControlling) {
        find.queryText = text
        beginFindQuery(using: editor)
    }

    func setFindCase(_ sensitivity: TextSearchCaseSensitivity, using editor: any IOSSourceEditorControlling) {
        guard find.caseSensitivity != sensitivity else { return }
        find.caseSensitivity = sensitivity
        beginFindQuery(using: editor)
    }

    func setFindWholeWord(_ wholeWord: Bool, using editor: any IOSSourceEditorControlling) {
        guard find.wholeWord != wholeWord else { return }
        find.wholeWord = wholeWord
        beginFindQuery(using: editor)
    }

    func setReplacement(_ replacement: String) {
        find.replacement = replacement
    }

    func noteFindFieldFocused(using editor: any IOSSourceEditorControlling) {
        guard let snapshot = editor.captureSnapshot() else { return }
        find.editorSelection = snapshot.selection
        find.hasEditorSelection = true
    }

    func beginFindQuery(using editor: any IOSSourceEditorControlling) {
        cancelReplaceAllTask()
        find.queryGeneration &+= 1
        find.pendingSteps = 0
        find.hasRevealedCurrentMatch = false
        find.session = nil
        find.context = nil
        findScheduler.cancel()
        guard let snapshot = editor.captureSnapshot() else {
            find.status = .empty
            find.counterText = ""
            find.message = ""
            return
        }
        find.editorSelection = snapshot.selection
        find.hasEditorSelection = true
        switch IOSFindQuery.classify(find.queryText) {
        case .empty:
            find.status = .empty
            find.counterText = ""
            find.message = ""
        case .invalid:
            find.status = .invalid
            find.counterText = ""
            find.message = IOSFindQuery.invalidMessage
        case .searchable:
            let gen = find.queryGeneration
            let rev = snapshot.revision
            let binding = snapshot.bindingID
            let text = snapshot.document.text
            let query = makeQuery()
            let caret = max(0, snapshot.selection.location)
            find.context = IOSAuthoringFindContext(snapshot: snapshot)
            find.status = .searching
            find.message = ""
            findScheduler.schedule(operation: {
                EditorFindSession.search(in: text, query: query, caretAnchorUTF16: caret)
            }, deliver: { [weak self] session in
                self?.receiveFind(session, generation: gen, revision: rev, bindingID: binding, using: editor)
            })
        }
    }

    func stepFind(by steps: Int, using editor: any IOSSourceEditorControlling) {
        guard steps != 0, let snapshot = editor.captureSnapshot(), snapshot.isFocused,
              !snapshot.hasMarkedText else { return }
        guard find.context?.matches(snapshot) == true else {
            beginFindQuery(using: editor)
            if find.status == .searching { find.pendingSteps = steps }
            return
        }
        if find.status == .searching {
            find.pendingSteps += steps
            return
        }
        guard var session = find.session, !session.matches.isEmpty else { return }
        if steps == 1, !find.hasRevealedCurrentMatch, let current = session.currentMatch,
           snapshot.selection != current.range
        {
            publishFind(session)
            revealFindMatch(in: session, snapshot: snapshot, using: editor)
            return
        }
        session = steps > 0 ? session.next() : session.previous()
        if abs(steps) > 1 { session = session.stepped(by: steps > 0 ? steps - 1 : steps + 1) }
        find.session = session
        publishFind(session)
        revealFindMatch(in: session, snapshot: snapshot, using: editor)
    }

    func useSelectionForFind(using editor: any IOSSourceEditorControlling) {
        guard let snapshot = editor.captureSnapshot() else { return }
        find.editorSelection = snapshot.selection
        find.hasEditorSelection = true
        let storage = snapshot.document.text as NSString
        let sel = snapshot.selection
        guard sel.location >= 0, sel.length > 0 else { return }
        let (end, overflow) = sel.location.addingReportingOverflow(sel.length)
        guard !overflow, end <= storage.length else { return }
        let selected = storage.substring(with: sel)
        guard IOSFindQuery.classify(selected) == .searchable else { return }
        find.queryText = selected
        beginFindQuery(using: editor)
    }

    func replaceCurrentMatch(using editor: any IOSSourceEditorControlling) {
        guard let snapshot = verifiedReplaceSnapshot(using: editor),
              let session = find.session, session.query == makeQuery(), let match = session.currentMatch
        else { return }
        if snapshot.selection != match.range {
            _ = editor.reveal(match.range, expected: snapshot.revision)
            return
        }
        switch EditorReplacePlanner.planOneMatch(
            session: session, source: snapshot.document.text, replacement: find.replacement
        ) {
        case let .failure(refusal): statusMessage = replacementMessage(refusal)
        case let .success(plan) where plan.isLiteralIdentical:
            install(
                EditorReplaceContinuationPlanning.afterLiteralIdentical(plan: plan, session: session),
                snapshot: snapshot, using: editor
            )
        case let .success(plan):
            let result = MarkdownEditResult(
                replacementRange: plan.match.range, replacementString: plan.replacement,
                newSelection: NSRange(location: plan.resumeUTF16, length: 0)
            )
            guard case let .applied(revision) = submit(result, snapshot: snapshot, name: "Replace", using: editor),
                  let latest = editor.captureSnapshot(), latest.revision == revision,
                  let planned = EditorReplaceSourceConstruction.replacedSource(
                      snapshot.document.text, ranges: [plan.match.range], replacement: plan.replacement
                  ),
                  ExactSourceText.matches(latest.document.text, planned)
            else { return }
            install(
                EditorReplaceContinuationPlanning.afterOneReplace(plan: plan, postWriteSource: latest.document.text),
                snapshot: latest, using: editor
            )
        }
    }

    func replaceAllMatches(using editor: any IOSSourceEditorControlling) {
        guard let snapshot = verifiedReplaceSnapshot(using: editor),
              let session = find.session, session.query == makeQuery()
        else { return }
        cancelReplaceAllTask()
        let source = snapshot.document.text
        let replacement = find.replacement
        let selection = snapshot.selection
        if source.utf16.count <= 65536, session.total <= 256 {
            finishPreparedReplaceAll(
                Self.prepareBatchWithContinuation(
                    session: session, source: source, replacement: replacement, selection: selection
                ),
                snapshot: snapshot, using: editor
            )
            return
        }
        let gen = find.queryGeneration
        let expectedBinding = snapshot.bindingID
        let expectedRevision = snapshot.revision
        replaceAllTask = Task { @MainActor [weak self] in
            let prepared = await Task.detached(priority: .userInitiated) {
                Self.prepareBatchWithContinuation(
                    session: session, source: source, replacement: replacement, selection: selection
                )
            }.value
            guard let self, !Task.isCancelled, find.queryGeneration == gen else { return }
            replaceAllTask = nil
            guard let live = editor.captureSnapshot(),
                  live.bindingID == expectedBinding, live.revision == expectedRevision,
                  !live.hasMarkedText, live.canWrite, live.isFocused
            else {
                statusMessage = IOSAuthoringCatalog.editRefusal
                return
            }
            finishPreparedReplaceAll(prepared, snapshot: live, using: editor)
        }
    }

    private func verifiedReplaceSnapshot(using editor: any IOSSourceEditorControlling) -> IOSSourceEditorSnapshot? {
        guard let snapshot = editor.captureSnapshot() else { return nil }
        if snapshot.hasMarkedText {
            statusMessage = IOSAuthoringCatalog.compositionRefusal
            return nil
        }
        guard snapshot.canWrite else {
            statusMessage = IOSAuthoringCatalog.readOnlyRefusal
            return nil
        }
        guard snapshot.isFocused else {
            statusMessage = IOSAuthoringCatalog.focusRefusal
            return nil
        }
        guard find.context?.matches(snapshot) == true else {
            beginFindQuery(using: editor)
            statusMessage = "The document changed. Find results are being refreshed."
            return nil
        }
        return find.status == .searching ? nil : snapshot
    }

    private func cancelReplaceAllTask() {
        replaceAllTask?.cancel()
        replaceAllTask = nil
    }

    private struct PreparedReplaceAll: Sendable {
        let batch: EditorReplacePreparedBatch
        let continuation: EditorReplaceContinuation
    }

    private nonisolated static func prepareBatchWithContinuation(
        session: EditorFindSession, source: String, replacement: String, selection: NSRange
    ) -> Result<PreparedReplaceAll, EditorReplaceBatchPreparationFailure> {
        switch EditorReplaceBatchPreparation.prepare(
            session: session, source: source, replacement: replacement, selection: selection,
            isCancelled: { Task.isCancelled }
        ) {
        case let .failure(failure): return .failure(failure)
        case let .success(batch):
            if Task.isCancelled { return .failure(.cancelled) }
            let continuation = EditorReplaceContinuationPlanning.afterBatch(
                plan: batch.plan, preWriteCurrentMatch: session.currentMatch,
                preWriteCaretUTF16: selection.location, postWriteSource: batch.expectedSource
            )
            return .success(PreparedReplaceAll(batch: batch, continuation: continuation))
        }
    }

    private func finishPreparedReplaceAll(
        _ prepared: Result<PreparedReplaceAll, EditorReplaceBatchPreparationFailure>,
        snapshot: IOSSourceEditorSnapshot, using editor: any IOSSourceEditorControlling
    ) {
        switch prepared {
        case let .failure(failure):
            guard case let .invalidPlan(refusal) = failure else { return }
            switch refusal {
            case .truncatedSession:
                statusMessage = "Replace All needs every match. Narrow the search and try again."
            case .projectedLengthOverflow:
                statusMessage = "That replacement would make the document too large."
            default: statusMessage = replacementMessage(refusal)
            }
        case let .success(ready):
            applyPrepared(ready.batch, continuation: ready.continuation, snapshot: snapshot, using: editor)
        }
    }

    private func applyPrepared(
        _ batch: EditorReplacePreparedBatch, continuation: EditorReplaceContinuation,
        snapshot: IOSSourceEditorSnapshot, using editor: any IOSSourceEditorControlling
    ) {
        let plan = batch.plan
        if plan.isNoOp {
            install(continuation, snapshot: snapshot, using: editor)
            _ = editor.reveal(continuation.collapsedSelection, expected: snapshot.revision)
            statusMessage = "Every match already has that text."
            find.message = statusMessage
            return
        }
        guard let enclosing = plan.enclosingRange, let slice = batch.replacementSlice else {
            statusMessage = IOSAuthoringCatalog.editRefusal
            return
        }
        let result = MarkdownEditResult(
            replacementRange: enclosing, replacementString: slice, newSelection: continuation.collapsedSelection
        )
        guard case let .applied(revision) = submit(result, snapshot: snapshot, name: "Replace All", using: editor),
              let latest = editor.captureSnapshot(), latest.revision == revision,
              ExactSourceText.matches(latest.document.text, batch.expectedSource)
        else { return }
        install(continuation, snapshot: latest, using: editor)
        statusMessage = plan.changedCount == 1 ? "Replaced 1 match." : "Replaced \(plan.changedCount) matches."
        find.message = statusMessage
    }

    func receiveFind(
        _ session: EditorFindSession, generation: UInt64, revision: IOSDocumentRevision,
        bindingID: UUID, using editor: any IOSSourceEditorControlling
    ) {
        guard generation == find.queryGeneration else { return }
        guard let live = editor.captureSnapshot(), live.bindingID == bindingID,
              live.revision == revision, find.context?.matches(live) == true
        else {
            find.pendingSteps = 0
            find.session = nil
            find.context = nil
            if find.status == .searching {
                find.status = .empty
                find.counterText = ""
                find.message = ""
            }
            return
        }
        var resolved = session
        let steps = find.pendingSteps
        if steps != 0 {
            resolved = resolved.stepped(by: steps)
            find.pendingSteps = 0
        }
        find.context = IOSAuthoringFindContext(snapshot: live)
        find.session = resolved
        publishFind(resolved)
        if steps != 0 { revealFindMatch(in: resolved, snapshot: live, using: editor) }
    }

    private func install(
        _ continuation: EditorReplaceContinuation, snapshot: IOSSourceEditorSnapshot,
        using editor: any IOSSourceEditorControlling
    ) {
        find.context = IOSAuthoringFindContext(snapshot: snapshot)
        find.session = continuation.session
        publishFind(continuation.session)
        if continuation.session.currentOrdinal != nil {
            revealFindMatch(in: continuation.session, snapshot: snapshot, using: editor)
        }
    }

    private func publishFind(_ session: EditorFindSession) {
        if session.total == 0 {
            find.status = .noResults
            find.counterText = ""
            find.message = IOSFindQuery.noResultsMessage
            return
        }
        find.status = .matches
        find.counterText = IOSFindQuery.counter(for: session)
        find.message = ""
    }

    private func revealFindMatch(
        in session: EditorFindSession, snapshot: IOSSourceEditorSnapshot,
        using editor: any IOSSourceEditorControlling
    ) {
        guard !snapshot.hasMarkedText, let match = session.currentMatch else { return }
        if editor.reveal(match.range, expected: snapshot.revision) { find.hasRevealedCurrentMatch = true }
    }

    private func makeQuery() -> TextSearchQuery {
        TextSearchQuery(pattern: find.queryText, caseSensitivity: find.caseSensitivity, wholeWord: find.wholeWord)
    }

    private func replacementMessage(_ refusal: EditorReplacePlanRefusal) -> String {
        switch refusal {
        case .invalidReplacement(.containsNewline): "Replacement can't contain a line break."
        case .invalidReplacement(.exceedsMaximumUTF16Length): "Replacement can't be longer than 256 characters."
        case .invalidReplacement(.valid): "Replacement isn't valid."
        case .emptySession, .noCurrentMatch: "There is no current match to replace."
        case .truncatedSession: "There are too many matches to replace safely. Narrow the search and try again."
        case .projectedLengthOverflow: "That replacement would make the document too large."
        }
    }
}
