import EditorKitIOS
import Foundation
import MarkdownCore

@MainActor
final class IOSAuthoringController: ObservableObject, IOSAuthoringActionProviding {
    private static let formatCommands: [IOSAuthoringActionID: MarkdownEditCommand] = [
        .bold: .format(.bold),
        .italic: .format(.italic),
        .code: .format(.inlineCode),
        .inlineCode: .format(.inlineCode),
        .strikethrough: .format(.strikethrough),
        .paragraph: .format(.paragraph),
        .quote: .format(.quote),
        .codeFence: .format(.codeFence),
        .inlineMath: .format(.insertInlineMath),
        .displayMath: .format(.insertDisplayMath),
        .checkbox: .toggleCheckbox,
        .formatTable: .formatTable,
    ]

    let actions = IOSAuthoringCatalog.actions
    let findScheduler: any IOSAuthoringFindScheduling
    var frontmatterObservation: (any IOSObservation)?
    var replaceAllTask: Task<Void, Never>?

    @Published var statusMessage = ""
    @Published var linkDraft: IOSLinkDraft?
    @Published var frontmatter = IOSFrontmatterModel()
    @Published var find = IOSFindModel()

    init(findScheduler: any IOSAuthoringFindScheduling = IOSAuthoringDetachedFindScheduler()) {
        self.findScheduler = findScheduler
    }

    func isEnabled(_ action: IOSAuthoringActionID, snapshot: IOSSourceEditorSnapshot?) -> Bool {
        guard let snapshot, snapshot.isFocused, !snapshot.hasMarkedText else { return false }
        switch action {
        case .find, .nextMatch, .previousMatch, .useSelectionForFind: return true
        default: return snapshot.canWrite
        }
    }

    func perform(_ action: IOSAuthoringActionID, using editor: any IOSSourceEditorControlling) {
        switch action {
        case .find:
            find.isPresented = true
            beginFindQuery(using: editor)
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
        guard let snapshot = editor.captureSnapshot() else { return }
        if snapshot.hasMarkedText {
            statusMessage = IOSAuthoringCatalog.compositionRefusal
            return
        }
        guard let command = editCommand(for: action) else { return }
        guard let planned = MarkdownEditing.apply(
            command, to: snapshot.document.text, selection: snapshot.selection, fileKind: snapshot.document.fileKind
        ) else {
            statusMessage = IOSAuthoringCatalog.formattingRefusal
            return
        }
        if planned.replacementString.isEmpty, planned.replacementRange.length == 0 {
            _ = editor.reveal(planned.newSelection, expected: snapshot.revision)
            return
        }
        submit(planned, snapshot: snapshot, name: IOSAuthoringCatalog.title(for: action), using: editor)
    }

    @discardableResult
    func submit(
        _ result: MarkdownEditResult, snapshot: IOSSourceEditorSnapshot, name: String,
        using editor: any IOSSourceEditorControlling
    ) -> IOSEditOutcome {
        let outcome = editor.apply(IOSAuthorizedEdit(
            bindingID: snapshot.bindingID, baseRevision: snapshot.revision,
            selectionGeneration: snapshot.selectionGeneration, accessGeneration: snapshot.accessGeneration,
            result: result, undoActionName: name
        ))
        statusMessage = if case .refused = outcome { IOSAuthoringCatalog.editRefusal } else { "" }
        return outcome
    }

    func setLinkLabel(_ label: String) {
        linkDraft?.label = label
    }

    func setLinkURL(_ url: String) {
        linkDraft?.url = url
    }

    func confirmLink(using editor: any IOSSourceEditorControlling) {
        guard let draft = linkDraft else { return }
        guard let result = IOSAuthoringLink.submission(planned: draft.planned, label: draft.label, url: draft.url)
        else {
            statusMessage = IOSAuthoringCatalog.formattingRefusal
            return
        }
        if case .applied = submit(result, snapshot: draft.snapshot, name: "Link", using: editor) { linkDraft = nil }
    }

    func performLink(using editor: any IOSSourceEditorControlling) {
        guard let snapshot = editor.captureSnapshot() else { return }
        if snapshot.hasMarkedText {
            statusMessage = IOSAuthoringCatalog.compositionRefusal
            return
        }
        guard let planned = MarkdownEditing.apply(
            .format(.link), to: snapshot.document.text, selection: snapshot.selection,
            fileKind: snapshot.document.fileKind
        ) else {
            statusMessage = IOSAuthoringCatalog.formattingRefusal
            return
        }
        guard IOSAuthoringLink.needsSheet(planned) else {
            submit(planned, snapshot: snapshot, name: "Link", using: editor)
            return
        }
        linkDraft = IOSLinkDraft(
            snapshot: snapshot, planned: planned, collectsLabel: IOSAuthoringLink.collectsLabel(planned)
        )
    }

    private func editCommand(for action: IOSAuthoringActionID) -> MarkdownEditCommand? {
        if case let .heading(level) = action { return .format(.heading(level: level)) }
        return Self.formatCommands[action]
    }
}

extension IOSAuthoringController {
    func noteFrontmatterSource(using editor: any IOSSourceEditorControlling) {
        if let snapshot = editor.captureSnapshot() { projectFrontmatter(snapshot) }
    }

    func startObservingFrontmatter(using editor: any IOSSourceEditorControlling) {
        stopObservingFrontmatter()
        noteFrontmatterSource(using: editor)
        guard let binding = editor as? any IOSSourceEditorBinding else { return }
        frontmatterObservation = binding.observe { [weak self] event in
            guard let self else { return }
            switch event {
            case let .snapshotChanged(snapshot): projectFrontmatter(snapshot)
            case let .detached(_, bindingID):
                guard frontmatter.projectedSnapshot?.bindingID == bindingID else { return }
                frontmatter.projectedSnapshot = nil
                frontmatter.acceptedText = ""
                frontmatter.acceptedDeterminingPrefix = ""
                frontmatter.acceptedHeadLength = nil
                frontmatter.acceptedParse = FrontmatterParseResult(block: nil)
                if frontmatter.drafts.isEmpty { frontmatter.capture = nil }
            }
        }
    }

    func stopObservingFrontmatter() {
        frontmatterObservation?.cancel()
        frontmatterObservation = nil
    }

    func beginFrontmatterDraft(using editor: any IOSSourceEditorControlling) {
        guard let snapshot = editor.captureSnapshot() else { return }
        projectFrontmatter(snapshot)
        if frontmatter.drafts.isEmpty {
            frontmatter.capture = snapshot
            frontmatter.needsRecapture = false
        }
    }

    func setFrontmatterDraft(key: String, value: FrontmatterValue, using editor: any IOSSourceEditorControlling) {
        if frontmatter.drafts.isEmpty { beginFrontmatterDraft(using: editor) }
        frontmatter.drafts[key] = value
    }

    func discardFrontmatterDrafts(using editor: any IOSSourceEditorControlling) {
        frontmatter.drafts.removeAll()
        frontmatter.capture = nil
        frontmatter.needsRecapture = false
        noteFrontmatterSource(using: editor)
        statusMessage = ""
    }

    func displayedFrontmatterValue(_ field: FrontmatterField) -> FrontmatterValue {
        guard let capture = frontmatter.capture, let projected = frontmatter.projectedSnapshot,
              capture.bindingID == projected.bindingID,
              capture.revision.documentID == projected.revision.documentID
        else { return field.value }
        return frontmatter.drafts[field.key] ?? field.value
    }

    private func projectFrontmatter(_ snapshot: IOSSourceEditorSnapshot) {
        let text = snapshot.document.text
        let prefix = Frontmatter.determiningPrefix(of: text)
        let sameIdentity = frontmatter.projectedSnapshot?.bindingID == snapshot.bindingID &&
            frontmatter.projectedSnapshot?.revision == snapshot.revision
        let samePrefix = frontmatter.projectedSnapshot != nil &&
            frontmatter.acceptedDeterminingPrefix.utf8.elementsEqual(prefix.utf8)
        if sameIdentity, samePrefix, frontmatter.acceptedText.utf8.count == text.utf8.count {
            if frontmatter.projectedSnapshot?.selection == snapshot.selection,
               frontmatter.projectedSnapshot?.selectionGeneration == snapshot.selectionGeneration,
               !frontmatter.drafts.isEmpty || frontmatter.capture?.revision == snapshot.revision { return }
            frontmatter.projectedSnapshot = snapshot
            if frontmatter.drafts.isEmpty {
                frontmatter.capture = snapshot
                frontmatter.needsRecapture = false
            }
            return
        }
        frontmatter.projectedSnapshot = snapshot
        frontmatter.acceptedText = text
        if !samePrefix {
            frontmatter.acceptedDeterminingPrefix = String(prefix)
            frontmatter.acceptedParse = Frontmatter.parse(text)
            frontmatter.acceptedHeadLength = IOSFrontmatterHead.length(of: text, parse: frontmatter.acceptedParse)
        }
        if frontmatter.drafts.isEmpty {
            frontmatter.capture = snapshot
            frontmatter.needsRecapture = false
        }
    }

    func commitFrontmatter(key: String, value: FrontmatterValue, using editor: any IOSSourceEditorControlling) {
        guard value.isEditable else {
            statusMessage = IOSAuthoringCatalog.frontmatterRefusal
            return
        }
        guard let fresh = editor.captureSnapshot() else { return }
        if let capture = frontmatter.capture,
           capture.bindingID != fresh.bindingID || capture.revision.documentID != fresh.revision.documentID
        {
            statusMessage = "This draft belongs to another document. Discard it before editing this document."
            projectFrontmatter(fresh)
            return
        }
        let snapshot: IOSSourceEditorSnapshot
        if frontmatter.needsRecapture || frontmatter.capture == nil {
            frontmatter.capture = fresh
            snapshot = fresh
        } else {
            snapshot = frontmatter.capture ?? fresh
        }
        if snapshot.hasMarkedText {
            statusMessage = IOSAuthoringCatalog.compositionRefusal
            frontmatter.drafts[key] = value
            frontmatter.needsRecapture = true
            return
        }
        guard let updated = Frontmatter.updating(snapshot.document.text, key: key, value: value) else {
            statusMessage = IOSAuthoringCatalog.frontmatterRefusal
            frontmatter.drafts[key] = value
            return
        }
        guard let result = IOSAuthoringSourceDiff.edit(
            from: snapshot.document.text, to: updated, selection: snapshot.selection
        ) else {
            frontmatter.drafts[key] = nil
            noteFrontmatterSource(using: editor)
            return
        }
        switch submit(result, snapshot: snapshot, name: "Frontmatter", using: editor) {
        case .applied:
            frontmatter.needsRecapture = false
            frontmatter.drafts[key] = nil
            frontmatter.capture = editor.captureSnapshot()
        case .refused:
            frontmatter.needsRecapture = true
            frontmatter.drafts[key] = value
        }
        noteFrontmatterSource(using: editor)
    }

    func toggleFrontmatterBool(key: String, using editor: any IOSSourceEditorControlling) {
        guard let snapshot = editor.captureSnapshot() else { return }
        if let capture = frontmatter.capture, !frontmatter.drafts.isEmpty,
           capture.bindingID != snapshot.bindingID || capture.revision.documentID != snapshot.revision.documentID
        {
            statusMessage = "This draft belongs to another document. Discard it before editing this document."
            projectFrontmatter(snapshot)
            return
        }
        frontmatter.capture = snapshot
        frontmatter.needsRecapture = false
        projectFrontmatter(snapshot)
        let current = frontmatter.drafts[key] ?? frontmatter.acceptedParse.block?.fieldValues[key]
        let next = if case let .bool(value) = current { !value } else { true }
        commitFrontmatter(key: key, value: .bool(next), using: editor)
    }

    func insertDefaultFrontmatter(date: String, using editor: any IOSSourceEditorControlling) {
        guard let snapshot = editor.captureSnapshot() else { return }
        projectFrontmatter(snapshot)
        let parsed = frontmatter.acceptedParse
        guard parsed.block == nil, parsed.error == nil else {
            statusMessage = "Frontmatter already exists in this document."
            return
        }
        if snapshot.hasMarkedText {
            statusMessage = IOSAuthoringCatalog.compositionRefusal
            return
        }
        let updated = Frontmatter.insertingDefaultBlock(into: snapshot.document.text, date: date)
        guard let result = IOSAuthoringSourceDiff.edit(
            from: snapshot.document.text, to: updated, selection: snapshot.selection
        ) else { return }
        if case .applied = submit(result, snapshot: snapshot, name: "Frontmatter", using: editor) {
            frontmatter.needsRecapture = false
            frontmatter.capture = editor.captureSnapshot()
        }
        noteFrontmatterSource(using: editor)
    }
}
