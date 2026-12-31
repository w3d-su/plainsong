import EditorKitIOS
import Foundation
import MarkdownCore
import SwiftUI
import WorkspaceKitIOS

enum IOSAuthoringCatalog {
    static let installsKeyCommands = false, formattingRefusal = "This format can't be applied here."
    static let readOnlyRefusal = "This document is read-only.", focusRefusal = "Return to the editor, then try again."
    static let compositionRefusal = "Finish the current composition first."
    static let editRefusal = "The document changed. Review the draft and try again."
    static let frontmatterRefusal = "This frontmatter field can't be written back."

    private static func act(_ id: IOSAuthoringActionID, _ tl: String, _ pl: IOSAuthoringActionPlacement,
                            _ ky: String? = nil, _ md: IOSKeyboardModifiers = []) -> IOSAuthoringAction
    {
        .init(id: id, title: tl, accessibilityLabel: tl, placement: pl, keyboardInput: ky, keyboardModifiers: md)
    }

    static let actions: [IOSAuthoringAction] = [
        act(.bold, "Bold", .toolbar, "b", .command), act(.italic, "Italic", .toolbar, "i", .command),
        act(.link, "Link", .toolbar, "k", .command),
    ] + (1 ... 6).map { act(.heading($0), "Heading \($0)", .toolbarGroup("Heading"), "\($0)", .command) } + [
        act(.inlineCode, "Inline Code", .toolbarGroup("Code")),
        act(.codeFence, "Code Fence", .toolbarGroup("Code"), "k", [.command, .shift]),
        act(.strikethrough, "Strikethrough", .formatMenu, "x", [.control, .command]),
        act(.paragraph, "Paragraph", .formatMenu, "0", .command),
        act(.quote, "Quote", .formatMenu, "q", [.command, .shift]),
        act(.inlineMath, "Insert Inline Math", .formatMenu), act(.displayMath, "Insert Display Math", .formatMenu),
        act(.checkbox, "Toggle Checkbox", .formatMenu, "l", .command),
        act(.formatTable, "Format Table", .formatMenu, "f", [.option, .command]),
        act(.find, "Find", .find, "f", .command), act(.nextMatch, "Find Next", .find, "g", .command),
        act(.previousMatch, "Find Previous", .find, "g", [.shift, .command]),
        act(.useSelectionForFind, "Use Selection for Find", .find, "e", .command),
        act(.singleReplace, "Replace", .find), act(.replaceAll, "Replace All", .find),
    ]

    static func title(for id: IOSAuthoringActionID) -> String {
        id == .code ? "Inline Code" : (actions.first { $0.id == id }?.title ?? "Edit")
    }

    static func keyboardIdentity(_ act: IOSAuthoringAction) -> String? {
        act.keyboardInput.map { "\(act.keyboardModifiers.rawValue):\($0)" }
    }
}

struct IOSLinkDraft: Identifiable {
    let id = UUID(); let snapshot: IOSSourceEditorSnapshot, planned: MarkdownEditResult
    var label = "", url = ""; let collectsLabel: Bool
}

struct IOSFrontmatterModel {
    var acceptedText = "", acceptedDeterminingPrefix = "", acceptedHeadLength: Int?
    var projectedSnapshot: IOSSourceEditorSnapshot?, capture: IOSSourceEditorSnapshot?, needsRecapture = false
    var drafts: [String: FrontmatterValue] = [:], acceptedParse = FrontmatterParseResult(block: nil)
}

enum IOSFrontmatterHead {
    static func length(of text: String, parse: FrontmatterParseResult) -> Int? {
        guard parse.hasFrontmatter, let body = Frontmatter.bodyStart(in: text),
              !body.needsLineEnding else { return nil }
        return body.utf16Offset
    }

    static func isShared(_ len: Int, by old: String, and new: String) -> Bool {
        let lhs = old.utf16.prefix(len); return lhs.count == len && lhs.elementsEqual(new.utf16.prefix(len))
    }
}

@MainActor protocol IOSAuthoringFindScheduling: AnyObject {
    func schedule(operation: @escaping @Sendable () -> EditorFindSession,
                  deliver: @escaping @MainActor (EditorFindSession) -> Void)
    func cancel()
}

@MainActor final class IOSAuthoringDetachedFindScheduler: IOSAuthoringFindScheduling {
    private let debounceNs: UInt64
    private var gen: UInt64 = 0, pendingGen: UInt64 = 0, pendingOp: (@Sendable () -> EditorFindSession)?
    private var pendingDel: (@MainActor (EditorFindSession) -> Void)?
    private var worker: Task<EditorFindSession, Never>?, runner: Task<Void, Never>?
    init(debounceNanoseconds: UInt64 = 0) {
        debounceNs = debounceNanoseconds
    }

    func schedule(operation: @escaping @Sendable () -> EditorFindSession,
                  deliver: @escaping @MainActor (EditorFindSession) -> Void)
    {
        gen &+= 1; pendingGen = gen; pendingOp = operation; pendingDel = deliver; worker?.cancel()
        guard runner == nil else { return }
        runner = Task { @MainActor [weak self] in
            while let self, let op = pendingOp, let del = pendingDel {
                let wkGen = pendingGen; pendingOp = nil; pendingDel = nil
                if debounceNs > 0 { try? await Task.sleep(nanoseconds: debounceNs); if gen != wkGen { continue } }
                let scan = Task.detached(priority: .userInitiated, operation: op); worker = scan
                let ses = await scan.value; worker = nil; if gen == wkGen { del(ses) }
            }
            self?.runner = nil
        }
    }

    func cancel() {
        gen &+= 1; pendingOp = nil; pendingDel = nil; worker?.cancel()
    }
}

extension IOSAuthoringController {
    func noteFrontmatterSource(using ed: any IOSSourceEditorControlling) {
        if let sn = ed.captureSnapshot() { projectFrontmatter(sn) }
    }

    func stopObservingFrontmatter() {
        frontmatterObservation?.cancel(); frontmatterObservation = nil
    }

    func startObservingFrontmatter(using editor: any IOSSourceEditorControlling) {
        stopObservingFrontmatter(); noteFrontmatterSource(using: editor)
        guard let binding = editor as? any IOSSourceEditorBinding else { return }
        frontmatterObservation = binding.observe { [weak self] ev in
            guard let self else { return }
            switch ev {
            case let .snapshotChanged(sn): projectFrontmatter(sn)
            case let .detached(_, bid) where frontmatter.projectedSnapshot?.bindingID == bid:
                frontmatter = .init(capture: frontmatter.drafts.isEmpty ? nil : frontmatter.capture,
                                    drafts: frontmatter.drafts)
            case .detached: break
            }
        }
    }

    func beginFrontmatterDraft(using editor: any IOSSourceEditorControlling) {
        guard let sn = editor.captureSnapshot() else { return }; projectFrontmatter(sn)
        if frontmatter.drafts.isEmpty { frontmatter.capture = sn; frontmatter.needsRecapture = false }
    }

    func setFrontmatterDraft(key: String, value: FrontmatterValue, using editor: any IOSSourceEditorControlling) {
        if frontmatter.drafts.isEmpty { beginFrontmatterDraft(using: editor) }; frontmatter.drafts[key] = value
    }

    func discardFrontmatterDrafts(using editor: any IOSSourceEditorControlling) {
        frontmatter.drafts.removeAll(); frontmatter.capture = nil; frontmatter.needsRecapture = false
        noteFrontmatterSource(using: editor); statusMessage = ""
    }

    func displayedFrontmatterValue(_ field: FrontmatterField) -> FrontmatterValue {
        guard let cap = frontmatter.capture, let proj = frontmatter.projectedSnapshot,
              cap.bindingID == proj.bindingID, cap.revision.documentID == proj.revision.documentID
        else { return field.value }; return frontmatter.drafts[field.key] ?? field.value
    }

    private func projectFrontmatter(_ sn: IOSSourceEditorSnapshot) {
        let text = sn.document.text, pre = Frontmatter.determiningPrefix(of: text), proj = frontmatter.projectedSnapshot
        let samePre = proj != nil && frontmatter.acceptedDeterminingPrefix.utf8.elementsEqual(pre.utf8)
        if proj?.bindingID == sn.bindingID, proj?.revision == sn.revision, samePre,
           frontmatter.acceptedText.utf8.count == text.utf8.count
        {
            if proj?.selection == sn.selection, proj?.selectionGeneration == sn.selectionGeneration,
               !frontmatter.drafts.isEmpty || frontmatter.capture?.revision == sn.revision { return }
        } else {
            frontmatter.acceptedText = text
            if !samePre {
                frontmatter.acceptedDeterminingPrefix = String(pre); frontmatter.acceptedParse = Frontmatter.parse(text)
                frontmatter.acceptedHeadLength = IOSFrontmatterHead.length(of: text, parse: frontmatter.acceptedParse)
            }
        }
        frontmatter.projectedSnapshot = sn
        if frontmatter.drafts.isEmpty { frontmatter.capture = sn; frontmatter.needsRecapture = false }
    }

    private func hasForeignDraft(for sn: IOSSourceEditorSnapshot, requireDrafts: Bool = false) -> Bool {
        guard let cap = frontmatter.capture, !requireDrafts || !frontmatter.drafts.isEmpty,
              cap.bindingID != sn.bindingID || cap.revision.documentID != sn.revision.documentID else { return false }
        statusMessage = "This draft belongs to another document. Discard it before editing this document."
        projectFrontmatter(sn); return true
    }

    func commitFrontmatter(key: String, value: FrontmatterValue, using editor: any IOSSourceEditorControlling) {
        guard value.isEditable else { statusMessage = IOSAuthoringCatalog.frontmatterRefusal; return }
        guard let fresh = editor.captureSnapshot(), !hasForeignDraft(for: fresh) else { return }
        if frontmatter.needsRecapture || frontmatter.capture == nil { frontmatter.capture = fresh }
        let sn = frontmatter.capture ?? fresh
        if sn.hasMarkedText {
            statusMessage = IOSAuthoringCatalog.compositionRefusal; frontmatter.drafts[key] = value
            frontmatter.needsRecapture = true; return
        }
        guard let upd = Frontmatter.updating(sn.document.text, key: key, value: value) else {
            statusMessage = IOSAuthoringCatalog.frontmatterRefusal; frontmatter.drafts[key] = value; return
        }
        guard let res = IOSAuthoringSourceDiff.edit(from: sn.document.text, to: upd, selection: sn.selection) else {
            frontmatter.drafts[key] = nil; noteFrontmatterSource(using: editor); return
        }
        if case .applied = submit(res, snapshot: sn, name: "Frontmatter", using: editor) {
            frontmatter.needsRecapture = false; frontmatter.drafts[key] = nil
            frontmatter.capture = editor.captureSnapshot()
        } else { frontmatter.needsRecapture = true; frontmatter.drafts[key] = value }
        noteFrontmatterSource(using: editor)
    }

    func toggleFrontmatterBool(key: String, using editor: any IOSSourceEditorControlling) {
        guard let sn = editor.captureSnapshot(), !hasForeignDraft(for: sn, requireDrafts: true) else { return }
        frontmatter.capture = sn; frontmatter.needsRecapture = false; projectFrontmatter(sn)
        let cur = frontmatter.drafts[key] ?? frontmatter.acceptedParse.block?.fieldValues[key]
        let next = if case let .bool(val) = cur { !val } else { true }
        commitFrontmatter(key: key, value: .bool(next), using: editor)
    }

    func insertDefaultFrontmatter(date: String, using editor: any IOSSourceEditorControlling) {
        guard let sn = editor.captureSnapshot() else { return }; projectFrontmatter(sn)
        guard frontmatter.acceptedParse.block == nil, frontmatter.acceptedParse.error == nil else {
            statusMessage = "Frontmatter already exists in this document."; return
        }
        if sn.hasMarkedText { statusMessage = IOSAuthoringCatalog.compositionRefusal; return }
        let upd = Frontmatter.insertingDefaultBlock(into: sn.document.text, date: date)
        guard let res = IOSAuthoringSourceDiff.edit(from: sn.document.text, to: upd, selection: sn.selection)
        else { return }
        if case .applied = submit(res, snapshot: sn, name: "Frontmatter", using: editor) {
            frontmatter.needsRecapture = false; frontmatter.capture = editor.captureSnapshot()
        }
        noteFrontmatterSource(using: editor)
    }
}

enum IOSAuthoringSourceDiff {
    static func edit(from old: String, to new: String, selection sel: NSRange) -> MarkdownEditResult? {
        if ExactSourceText.matches(old, new) { return nil }
        var oldC = old, newC = new; oldC.makeContiguousUTF8(); newC.makeContiguousUTF8()
        let old16 = oldC.utf16.count; guard let selEnd = endOf(sel), selEnd <= old16 else { return nil }
        let (rawPre, rawSuf): (Int, Int) = oldC.utf8.withContiguousStorageIfAvailable { lBuf in
            newC.utf8.withContiguousStorageIfAvailable { rBuf in
                let lim = min(lBuf.count, rBuf.count)
                let pre = (0 ..< lim).first { lBuf[$0] != rBuf[$0] } ?? lim
                let maxS = min(lBuf.count - pre, rBuf.count - pre)
                let suf = (0 ..< maxS).first { lBuf[lBuf.count - 1 - $0] != rBuf[rBuf.count - 1 - $0] } ?? maxS
                return (pre, suf)
            }
        }.flatMap { $0 } ?? (0, 0)
        let ok: (String.Index, String) -> Bool = {
            $0 == $1.startIndex || $0 == $1.endIndex || $1.index(before: $1.index(after: $0)) == $0
        }
        let o8 = oldC.utf8, n8 = newC.utf8
        var preO = o8.index(oldC.startIndex, offsetBy: rawPre), preN = n8.index(newC.startIndex, offsetBy: rawPre)
        while preO > oldC.startIndex, !(ok(preO, oldC) && ok(preN, newC)) {
            preO = o8.index(before: preO); preN = n8.index(before: preN)
        }
        let preB = o8.distance(from: oldC.startIndex, to: preO)
        let sufB = min(rawSuf, min(o8.count - preB, n8.count - preB))
        var sufO = o8.index(oldC.endIndex, offsetBy: -sufB), sufN = n8.index(newC.endIndex, offsetBy: -sufB)
        while sufO < oldC.endIndex, sufN < newC.endIndex, !(ok(sufO, oldC) && ok(sufN, newC)) {
            sufO = o8.index(after: sufO); sufN = n8.index(after: sufN)
        }
        let pre16 = oldC.utf16.distance(from: oldC.startIndex, to: preO)
        let oldMid = oldC.utf16.distance(from: preO, to: sufO), newMid = newC.utf16.distance(from: preN, to: sufN)
        guard oldMid > 0 || newMid > 0 else { return nil }; let rng = NSRange(location: pre16, length: oldMid)
        guard let map = mapSelection(sel, replacement: rng, newMiddleLength: newMid, newLength: old16 - oldMid + newMid)
        else { return nil }
        return .init(replacementRange: rng, replacementString: String(newC[preN ..< sufN]), newSelection: map)
    }

    static func mapSelection(_ sel: NSRange, replacement rep: NSRange, newMiddleLength: Int,
                             newLength: Int) -> NSRange?
    {
        guard let selEnd = endOf(sel), let repEnd = endOf(rep) else { return nil }
        if selEnd <= rep.location, sel.location < rep.location { return selEnd <= newLength ? sel : nil }
        if sel.location >= repEnd {
            let (loc, over) = sel.location.addingReportingOverflow(newMiddleLength - rep.length)
            guard !over, loc >= 0 else { return nil }; let moved = NSRange(location: loc, length: sel.length)
            return endOf(moved).map { $0 <= newLength } == true ? moved : nil
        }
        let (end, over) = rep.location.addingReportingOverflow(newMiddleLength)
        return (!over && end <= newLength) ? NSRange(location: end, length: 0) : nil
    }

    static func floor(_ offset: Int, in text: String) -> Int {
        let units = text.utf16; guard offset > 0 else { return 0 }
        guard let idx = units.index(units.startIndex, offsetBy: offset, limitedBy: units.endIndex), idx < units.endIndex
        else { return units.count }
        return units.distance(from: units.startIndex, to: text.index(before: text.index(after: idx)))
    }

    private static func endOf(_ rng: NSRange) -> Int? {
        guard rng.location >= 0, rng.length >= 0 else { return nil }
        let (end, over) = rng.location.addingReportingOverflow(rng.length); return over ? nil : end
    }
}

struct IOSAuthoringFrontmatterPanel<Editor: IOSSourceEditorControlling>: View {
    @ObservedObject var controller: IOSAuthoringController
    let editor: Editor
    var body: some View {
        let parse = controller.frontmatter.acceptedParse, ctrl = controller, ed = editor
        let field = { (ky: String, val: String, mk: @escaping (String) -> FrontmatterValue) in
            CommitField(ctrl: ctrl, ed: ed, key: ky, initial: val, make: mk)
        }
        let fmt = {
            let df = DateFormatter(); df.calendar = .init(identifier: .gregorian)
            df.timeZone = .init(secondsFromGMT: 0); df.dateFormat = "yyyy-MM-dd"; return df.string(from: Date())
        }
        VStack(alignment: .leading) {
            if let err = parse.error {
                Text(parse.block?.rawYAML ?? "").accessibilityLabel("Frontmatter source")
                Text(err.message).accessibilityLabel(err.message)
            } else if parse.block == nil {
                iosBtn("Add Frontmatter", prominent: true) { ctrl.insertDefaultFrontmatter(date: fmt(), using: ed) }
                    .accessibilityLabel("Add Frontmatter")
            } else if let fields = parse.block?.fields {
                ForEach(fields) { fd in
                    if fd.value.isEditable {
                        switch ctrl.displayedFrontmatterValue(fd) {
                        case let .bool(val):
                            Toggle(
                                fd.key,
                                isOn: .ios({ val }, { _ in ctrl.toggleFrontmatterBool(key: fd.key, using: ed) })
                            )
                        case let .string(val): field(fd.key, val, FrontmatterValue.string)
                        case let .date(val): field(fd.key, val, FrontmatterValue.date)
                        case let .stringList(vs):
                            field(fd.key, vs.joined(separator: ", ")) {
                                .stringList($0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
                            }
                        case .raw: EmptyView()
                        }
                    } else { Text(fd.rawValue ?? fd.value.stringValue).accessibilityLabel(fd.key) }
                }
            }
            if !ctrl.frontmatter.drafts.isEmpty {
                iosBtn("Discard Draft") { ctrl.discardFrontmatterDrafts(using: ed) }
                    .accessibilityLabel("Discard frontmatter draft")
            }
            if !ctrl.statusMessage.isEmpty { Text(ctrl.statusMessage).accessibilityLabel(ctrl.statusMessage) }
        }.onAppear { ctrl.startObservingFrontmatter(using: ed) }.onDisappear { ctrl.stopObservingFrontmatter() }
    }
}

private struct CommitField<Editor: IOSSourceEditorControlling>: View {
    let ctrl: IOSAuthoringController, ed: Editor, key: String, initial: String, make: (String) -> FrontmatterValue
    @State private var text = ""
    @FocusState private var isFocused: Bool
    var body: some View {
        let save = { ctrl.commitFrontmatter(key: key, value: make(text), using: ed) }
        TextField(key, text: $text).focused($isFocused).accessibilityLabel(key).onAppear { text = initial }
            .onChange(of: isFocused) { _, foc in
                if foc { ctrl.beginFrontmatterDraft(using: ed) } else if text != initial { save() }
            }
            .onChange(of: text) { _, val in
                if isFocused, val != initial { ctrl.setFrontmatterDraft(key: key, value: make(val), using: ed) }
            }
            .onChange(of: initial) { _, val in text = val }.onSubmit(save)
            .onDisappear { if isFocused, text != initial { save() } }
    }
}

struct IOSAuthoringFindBar<Editor: IOSSourceEditorControlling>: View {
    @ObservedObject var controller: IOSAuthoringController
    let editor: Editor
    @FocusState private var findFieldFocused: Bool
    var body: some View {
        let ctrl = controller, ed = editor
        let wordB = Binding.ios({ ctrl.find.wholeWord }, {
            guard ctrl.find.wholeWord != $0 else { return }; ctrl.find.wholeWord = $0; ctrl.beginFindQuery(using: ed)
        })
        VStack(alignment: .leading, spacing: 12) {
            TextField("Find", text: .ios({ ctrl.find.queryText }, { ctrl.setFindQuery($0, using: ed) }))
                .iosPlainField().submitLabel(.search).focused($findFieldFocused).accessibilityLabel("Find")
                .onChange(of: findFieldFocused) { _, foc in if foc { ctrl.noteFindFieldFocused(using: ed) } }
            iosCasePicker(.ios({ ctrl.find.caseSensitivity }, { ctrl.setFindCase($0, using: ed) }), "Find case")
            Toggle("Whole Word", isOn: wordB).accessibilityLabel("Whole Word")
            Text(ctrl.find.counterText).font(.callout).accessibilityLabel("Find count")
            if !ctrl.find.message.isEmpty {
                Text(ctrl.find.message).iosMuted(.callout).iosWrap().accessibilityLabel(ctrl.find.message)
            }
            HStack(spacing: 12) {
                iosBtn("Find Next", fill: true) { ctrl.perform(.nextMatch, using: ed) }
                    .accessibilityHint("Show the next match")
                iosBtn("Find Previous", fill: true) { ctrl.perform(.previousMatch, using: ed) }
                    .accessibilityHint("Show the previous match")
            }
            TextField("Replace", text: .ios({ ctrl.find.replacement }, ctrl.setReplacement)).iosPlainField()
                .accessibilityLabel("Replace")
            HStack(spacing: 12) {
                iosBtn("Replace", fill: true) { ctrl.perform(.singleReplace, using: ed) }.accessibilityLabel("Replace")
                iosBtn("Replace All", prominent: true, fill: true) { ctrl.perform(.replaceAll, using: ed) }
                    .accessibilityLabel("Replace all matches")
                    .accessibilityHint("Replace every match in this document. One undo restores the previous text.")
            }
        }
    }
}
