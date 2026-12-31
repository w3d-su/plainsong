import EditorKitIOS
import Foundation
import MarkdownCore

enum IOSFindStatus: Equatable { case empty, invalid, searching, noResults, matches }
struct IOSAuthoringFindContext { let bindingID: UUID, revision: IOSDocumentRevision, source: String }

struct IOSFindModel {
    var isPresented = false, queryText = "", caseSensitivity: TextSearchCaseSensitivity = .smart, wholeWord = false
    var replacement = "", status: IOSFindStatus = .empty, counterText = "", message = "", session: EditorFindSession?
    var context: IOSAuthoringFindContext?, queryGeneration: UInt64 = 0, pendingSteps = 0
    var hasRevealedCurrentMatch = false, editorSelection = NSRange(location: 0, length: 0), hasEditorSelection = false
}

enum IOSFindQuery {
    static let invalidMessage = "Find text can't contain a line break or more than 256 characters."
    static let noResultsMessage = "No results."
}

@MainActor final class IOSAuthoringController: ObservableObject, IOSAuthoringActionProviding {
    private static let formatCommands: [IOSAuthoringActionID: MarkdownEditCommand] = [
        .bold: .format(.bold), .italic: .format(.italic), .code: .format(.inlineCode),
        .inlineCode: .format(.inlineCode), .strikethrough: .format(.strikethrough),
        .paragraph: .format(.paragraph), .quote: .format(.quote), .codeFence: .format(.codeFence),
        .inlineMath: .format(.insertInlineMath), .displayMath: .format(.insertDisplayMath),
        .checkbox: .toggleCheckbox, .formatTable: .formatTable,
    ]
    let actions = IOSAuthoringCatalog.actions, findScheduler: any IOSAuthoringFindScheduling
    var frontmatterObservation: (any IOSObservation)?, replaceAllTask: Task<Void, Never>?
    @Published var statusMessage = ""
    @Published var linkDraft: IOSLinkDraft?
    @Published var frontmatter = IOSFrontmatterModel()
    @Published var find = IOSFindModel()

    init(findScheduler: any IOSAuthoringFindScheduling = IOSAuthoringDetachedFindScheduler()) {
        self.findScheduler = findScheduler
    }

    func isEnabled(_ action: IOSAuthoringActionID, snapshot: IOSSourceEditorSnapshot?) -> Bool {
        guard let sn = snapshot, sn.isFocused, !sn.hasMarkedText else { return false }
        return [.find, .nextMatch, .previousMatch, .useSelectionForFind].contains(action) ? true : sn.canWrite
    }

    func perform(_ action: IOSAuthoringActionID, using editor: any IOSSourceEditorControlling) {
        switch action {
        case .find: find.isPresented = true; beginFindQuery(using: editor)
        case .nextMatch: stepFind(by: 1, using: editor)
        case .previousMatch: stepFind(by: -1, using: editor)
        case .useSelectionForFind: useSelectionForFind(using: editor)
        case .singleReplace: replaceCurrentMatch(using: editor)
        case .replaceAll: replaceAllMatches(using: editor)
        case .link: performLink(using: editor)
        default: performFormat(action, using: editor)
        }
    }

    func performFormat(_ action: IOSAuthoringActionID, using editor: any IOSSourceEditorControlling) {
        guard let sn = editor.captureSnapshot() else { return }
        if sn.hasMarkedText { statusMessage = IOSAuthoringCatalog.compositionRefusal; return }
        let cmd: MarkdownEditCommand? = if case let .heading(lvl) = action {
            .format(.heading(level: lvl))
        } else { Self.formatCommands[action] }
        guard let cmd else { return }; let doc = sn.document
        guard let pl = MarkdownEditing.apply(cmd, to: doc.text, selection: sn.selection, fileKind: doc.fileKind) else {
            statusMessage = IOSAuthoringCatalog.formattingRefusal; return
        }
        if pl.replacementString.isEmpty, pl.replacementRange.length == 0 {
            _ = editor.reveal(pl.newSelection, expected: sn.revision); return
        }
        submit(pl, snapshot: sn, name: IOSAuthoringCatalog.title(for: action), using: editor)
    }

    @discardableResult func submit(_ res: MarkdownEditResult, snapshot sn: IOSSourceEditorSnapshot, name: String,
                                   using editor: any IOSSourceEditorControlling) -> IOSEditOutcome
    {
        let out = editor.apply(.init(bindingID: sn.bindingID, baseRevision: sn.revision,
                                     selectionGeneration: sn.selectionGeneration, accessGeneration: sn.accessGeneration,
                                     result: res, undoActionName: name))
        statusMessage = if case .refused = out { IOSAuthoringCatalog.editRefusal } else { "" }; return out
    }

    func setLinkLabel(_ label: String) {
        linkDraft?.label = label
    }

    func setLinkURL(_ url: String) {
        linkDraft?.url = url
    }

    func confirmLink(using editor: any IOSSourceEditorControlling) {
        guard let dr = linkDraft else { return }; let pl = dr.planned, res: MarkdownEditResult
        let empty = pl.replacementString == "[]()"
        if (empty && dr.label.isEmpty && dr.url.isEmpty) || (!empty && dr.url.isEmpty) { res = pl } else {
            let rep: String
            if empty { rep = "[\(dr.label)](\(dr.url))" } else {
                let str = pl.replacementString as NSString,
                    loc = pl.newSelection.location - pl.replacementRange.location
                guard pl.newSelection.length == 0, loc >= 0, loc <= str.length else {
                    statusMessage = IOSAuthoringCatalog.formattingRefusal; return
                }
                rep = str.substring(to: loc) + dr.url + str.substring(from: loc)
            }
            let (end, over) = pl.replacementRange.location.addingReportingOverflow((rep as NSString).length)
            guard !over, end >= 0 else { statusMessage = IOSAuthoringCatalog.formattingRefusal; return }
            res = .init(replacementRange: pl.replacementRange, replacementString: rep,
                        newSelection: .init(location: end, length: 0))
        }
        if case .applied = submit(res, snapshot: dr.snapshot, name: "Link", using: editor) { linkDraft = nil }
    }

    func performLink(using editor: any IOSSourceEditorControlling) {
        guard let sn = editor.captureSnapshot() else { return }
        if sn.hasMarkedText { statusMessage = IOSAuthoringCatalog.compositionRefusal; return }
        guard let pl = MarkdownEditing.apply(.format(.link), to: sn.document.text, selection: sn.selection,
                                             fileKind: sn.document.fileKind)
        else { statusMessage = IOSAuthoringCatalog.formattingRefusal; return }; let rep = pl.replacementString
        guard rep == "[]()" || (rep.hasPrefix("[") && rep.hasSuffix("]()")) else {
            submit(pl, snapshot: sn, name: "Link", using: editor); return
        }
        linkDraft = .init(snapshot: sn, planned: pl, collectsLabel: rep == "[]()")
    }
}

extension IOSAuthoringController {
    private typealias PreparedBatch = (batch: EditorReplacePreparedBatch, cont: EditorReplaceContinuation)
    func setFindQuery(_ text: String, using ed: any IOSSourceEditorControlling) {
        find.queryText = text; beginFindQuery(using: ed)
    }

    func setReplacement(_ rep: String) {
        find.replacement = rep
    }

    func setFindCase(_ sens: TextSearchCaseSensitivity, using ed: any IOSSourceEditorControlling) {
        guard find.caseSensitivity != sens else { return }; find.caseSensitivity = sens; beginFindQuery(using: ed)
    }

    func noteFindFieldFocused(using ed: any IOSSourceEditorControlling) {
        if let sn = ed.captureSnapshot() { find.editorSelection = sn.selection; find.hasEditorSelection = true }
    }

    func beginFindQuery(using editor: any IOSSourceEditorControlling) {
        replaceAllTask?.cancel(); replaceAllTask = nil; find.queryGeneration &+= 1; find.pendingSteps = 0
        find.hasRevealedCurrentMatch = false; find.session = nil; find.context = nil; findScheduler.cancel()
        let clear = { (st: IOSFindStatus, msg: String) in
            self.find.status = st; self.find.counterText = ""; self.find.message = msg
        }
        guard let sn = editor.captureSnapshot() else { clear(.empty, ""); return }
        find.editorSelection = sn.selection; find.hasEditorSelection = true; let pat = find.queryText
        if pat.isEmpty { clear(.empty, ""); return }
        if pat.contains(where: \.isNewline) || pat.utf16.count > TextSearchEngine.maximumPatternUTF16Length {
            clear(.invalid, IOSFindQuery.invalidMessage); return
        }
        let (gen, rev, bid, txt) = (find.queryGeneration, sn.revision, sn.bindingID, sn.document.text)
        let qry = TextSearchQuery(pattern: pat, caseSensitivity: find.caseSensitivity, wholeWord: find.wholeWord)
        let caret = max(0, sn.selection.location); find.context = .init(bindingID: bid, revision: rev, source: txt)
        find.status = .searching; find.message = ""
        findScheduler.schedule(operation: { EditorFindSession.search(in: txt, query: qry, caretAnchorUTF16: caret) },
                               deliver: { [weak self] in self?.receiveFind($0, gen, rev, bid, editor) })
    }

    func stepFind(by steps: Int, using editor: any IOSSourceEditorControlling) {
        guard steps != 0, let sn = editor.captureSnapshot(), sn.isFocused, !sn.hasMarkedText else { return }
        guard contextMatches(sn) else {
            beginFindQuery(using: editor); if find.status == .searching { find.pendingSteps = steps }; return
        }
        if find.status == .searching { find.pendingSteps += steps; return }
        guard var ses = find.session, !ses.matches.isEmpty else { return }
        if steps == 1, !find.hasRevealedCurrentMatch, let cur = ses.currentMatch, sn.selection != cur.range {
            publishFind(ses); revealFindMatch(ses, sn, editor); return
        }
        ses = steps > 0 ? ses.next() : ses.previous()
        if abs(steps) > 1 { ses = ses.stepped(by: steps > 0 ? steps - 1 : steps + 1) }
        find.session = ses; publishFind(ses); revealFindMatch(ses, sn, editor)
    }

    func useSelectionForFind(using editor: any IOSSourceEditorControlling) {
        guard let sn = editor.captureSnapshot() else { return }
        find.editorSelection = sn.selection; find.hasEditorSelection = true
        let src = sn.document.text as NSString, sel = sn.selection
        guard sel.location >= 0, sel.length > 0 else { return }
        let (end, over) = sel.location.addingReportingOverflow(sel.length)
        guard !over, end <= src.length else { return }; let chosen = src.substring(with: sel)
        guard !chosen.isEmpty, !chosen.contains(where: \.isNewline),
              chosen.utf16.count <= TextSearchEngine.maximumPatternUTF16Length else { return }
        find.queryText = chosen; beginFindQuery(using: editor)
    }

    func replaceCurrentMatch(using editor: any IOSSourceEditorControlling) {
        guard let (sn, ses) = verifiedReplaceSession(editor), let mt = ses.currentMatch else { return }
        if sn.selection != mt.range { _ = editor.reveal(mt.range, expected: sn.revision); return }
        let src = sn.document.text, rep = find.replacement
        switch EditorReplacePlanner.planOneMatch(session: ses, source: src, replacement: rep) {
        case let .failure(ref): statusMessage = replacementMessage(ref)
        case let .success(pl) where pl.isLiteralIdentical:
            install(EditorReplaceContinuationPlanning.afterLiteralIdentical(plan: pl, session: ses), sn, editor)
        case let .success(pl):
            let res = MarkdownEditResult(replacementRange: pl.match.range, replacementString: pl.replacement,
                                         newSelection: NSRange(location: pl.resumeUTF16, length: 0))
            guard case let .applied(rev) = submit(res, snapshot: sn, name: "Replace", using: editor),
                  let cur = editor.captureSnapshot(), cur.revision == rev,
                  let exp = EditorReplaceSourceConstruction.replacedSource(src, ranges: [pl.match.range],
                                                                           replacement: pl.replacement),
                  ExactSourceText.matches(cur.document.text, exp) else { return }
            install(EditorReplaceContinuationPlanning.afterOneReplace(plan: pl, postWriteSource: cur.document.text),
                    cur, editor)
        }
    }

    func replaceAllMatches(using editor: any IOSSourceEditorControlling) {
        guard let (sn, ses) = verifiedReplaceSession(editor) else { return }
        replaceAllTask?.cancel(); replaceAllTask = nil
        let (src, rep, sel) = (sn.document.text, find.replacement, sn.selection)
        if src.utf16.count <= 65536, ses.total <= 256 {
            finishPreparedReplaceAll(Self.prepareBatch(ses, src, rep, sel), sn, editor); return
        }
        let (gen, bid, rev) = (find.queryGeneration, sn.bindingID, sn.revision)
        replaceAllTask = Task { @MainActor [weak self] in
            let prep = await Task.detached(priority: .userInitiated) { Self.prepareBatch(ses, src, rep, sel) }.value
            guard let self, !Task.isCancelled, find.queryGeneration == gen else { return }; replaceAllTask = nil
            guard let live = editor.captureSnapshot(), live.bindingID == bid, live.revision == rev,
                  !live.hasMarkedText, live.canWrite, live.isFocused
            else { statusMessage = IOSAuthoringCatalog.editRefusal; return }
            finishPreparedReplaceAll(prep, live, editor)
        }
    }

    private func verifiedReplaceSession(_ editor: any IOSSourceEditorControlling)
        -> (IOSSourceEditorSnapshot, EditorFindSession)?
    {
        guard let sn = editor.captureSnapshot() else { return nil }
        if sn.hasMarkedText { statusMessage = IOSAuthoringCatalog.compositionRefusal; return nil }
        guard sn.canWrite else { statusMessage = IOSAuthoringCatalog.readOnlyRefusal; return nil }
        guard sn.isFocused else { statusMessage = IOSAuthoringCatalog.focusRefusal; return nil }
        guard contextMatches(sn) else {
            beginFindQuery(using: editor)
            statusMessage = "The document changed. Find results are being refreshed."; return nil
        }
        let (pat, cs, ww) = (find.queryText, find.caseSensitivity, find.wholeWord)
        let qry = TextSearchQuery(pattern: pat, caseSensitivity: cs, wholeWord: ww)
        guard find.status != .searching, let ses = find.session, ses.query == qry else { return nil }; return (sn, ses)
    }

    private nonisolated static func prepareBatch(_ ses: EditorFindSession, _ src: String, _ rep: String,
                                                 _ sel: NSRange)
        -> Result<PreparedBatch, EditorReplaceBatchPreparationFailure>
    {
        let prep = EditorReplaceBatchPreparation.prepare(session: ses, source: src, replacement: rep,
                                                         selection: sel, isCancelled: { Task.isCancelled })
        guard case let .success(batch) = prep else {
            if case let .failure(fail) = prep { return .failure(fail) }; return .failure(.cancelled)
        }
        if Task.isCancelled { return .failure(.cancelled) }; let cur = ses.currentMatch, exp = batch.expectedSource
        let cont = EditorReplaceContinuationPlanning.afterBatch(plan: batch.plan, preWriteCurrentMatch: cur,
                                                                preWriteCaretUTF16: sel.location, postWriteSource: exp)
        return .success((batch, cont))
    }

    private func finishPreparedReplaceAll(_ prep: Result<PreparedBatch, EditorReplaceBatchPreparationFailure>,
                                          _ sn: IOSSourceEditorSnapshot, _ editor: any IOSSourceEditorControlling)
    {
        switch prep {
        case let .failure(fail):
            guard case let .invalidPlan(ref) = fail else { return }
            statusMessage = switch ref {
            case .truncatedSession: "Replace All needs every match. Narrow the search and try again."
            case .projectedLengthOverflow: "That replacement would make the document too large."
            default: replacementMessage(ref)
            }
        case let .success((batch, cont)):
            let plan = batch.plan
            if plan.isNoOp {
                install(cont, sn, editor); _ = editor.reveal(cont.collapsedSelection, expected: sn.revision)
                statusMessage = "Every match already has that text."; find.message = statusMessage; return
            }
            guard let enc = plan.enclosingRange, let slice = batch.replacementSlice
            else { statusMessage = IOSAuthoringCatalog.editRefusal; return }
            let res = MarkdownEditResult(replacementRange: enc, replacementString: slice,
                                         newSelection: cont.collapsedSelection)
            guard case let .applied(rev) = submit(res, snapshot: sn, name: "Replace All", using: editor),
                  let cur = editor.captureSnapshot(), cur.revision == rev,
                  ExactSourceText.matches(cur.document.text, batch.expectedSource) else { return }
            install(cont, cur, editor)
            statusMessage = plan.changedCount == 1 ? "Replaced 1 match." : "Replaced \(plan.changedCount) matches."
            find.message = statusMessage
        }
    }

    func receiveFind(_ ses: EditorFindSession, _ gen: UInt64, _ rev: IOSDocumentRevision, _ bid: UUID,
                     _ editor: any IOSSourceEditorControlling)
    {
        guard gen == find.queryGeneration else { return }
        guard let live = editor.captureSnapshot(), live.bindingID == bid, live.revision == rev, contextMatches(live)
        else {
            find.pendingSteps = 0; find.session = nil; find.context = nil
            if find.status == .searching { find.status = .empty; find.counterText = ""; find.message = "" }; return
        }
        var res = ses; let steps = find.pendingSteps
        if steps != 0 { res = res.stepped(by: steps); find.pendingSteps = 0 }
        find.context = .init(bindingID: live.bindingID, revision: live.revision, source: live.document.text)
        find.session = res; publishFind(res); if steps != 0 { revealFindMatch(res, live, editor) }
    }

    private func contextMatches(_ sn: IOSSourceEditorSnapshot) -> Bool {
        guard let cx = find.context else { return false }
        return cx.bindingID == sn.bindingID && cx.revision == sn.revision
            && ExactSourceText.matches(cx.source, sn.document.text)
    }

    private func install(_ cont: EditorReplaceContinuation, _ sn: IOSSourceEditorSnapshot,
                         _ editor: any IOSSourceEditorControlling)
    {
        find.context = .init(bindingID: sn.bindingID, revision: sn.revision, source: sn.document.text)
        find.session = cont.session; publishFind(cont.session)
        if cont.session.currentOrdinal != nil { revealFindMatch(cont.session, sn, editor) }
    }

    private func publishFind(_ ses: EditorFindSession) {
        if ses.total == 0 {
            find.status = .noResults; find.counterText = ""; find.message = IOSFindQuery.noResultsMessage; return
        }
        find.status = .matches; find.message = ""
        find.counterText = "\(ses.currentOrdinal ?? 0) / \(ses.isTruncated ? "10,000+" : "\(ses.total)")"
    }

    private func revealFindMatch(_ ses: EditorFindSession, _ sn: IOSSourceEditorSnapshot,
                                 _ editor: any IOSSourceEditorControlling)
    {
        guard !sn.hasMarkedText, let mt = ses.currentMatch else { return }
        if editor.reveal(mt.range, expected: sn.revision) { find.hasRevealedCurrentMatch = true }
    }

    private func replacementMessage(_ ref: EditorReplacePlanRefusal) -> String {
        switch ref {
        case .invalidReplacement(.containsNewline): "Replacement can't contain a line break."
        case .invalidReplacement(.exceedsMaximumUTF16Length): "Replacement can't be longer than 256 characters."
        case .invalidReplacement(.valid): "Replacement isn't valid."
        case .emptySession, .noCurrentMatch: "There is no current match to replace."
        case .truncatedSession: "There are too many matches to replace safely. Narrow the search and try again."
        case .projectedLengthOverflow: "That replacement would make the document too large."
        }
    }
}
