import Combine
import EditorKitIOS
import Foundation
import MarkdownCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WorkspaceCore
import WorkspaceKitIOS

private typealias Scene = IOSDocumentSceneController
struct IOSConflictCopyDraft: Identifiable, Sendable { let id: UUID, suggestedFilename: String }
struct IOSConflictCopyPickerRequest: Identifiable, Sendable { let id: UUID, draftID: UUID, filename: String }
struct IOSConflictCopyNotice: Identifiable, Sendable { let id = UUID(); let title: String, message: String }
struct IOSCloudVersionRequest: Identifiable { let id = UUID(); let documentID: IOSDocumentIdentity }

enum IOSConflictCopyFailure: Error, Equatable, Sendable {
    case originChanged, sourceChanged, destinationChanged, invalidFilename, alreadyExists, unavailable, cancelled
}

enum IOSConflictCopyOutcome: Equatable, Sendable {
    case saved(filename: String), refused(IOSConflictCopyFailure, copyMayExist: Bool), cancelled
}

enum IOSConflictCopyFilename {
    static func suggested(for url: URL, issuance: UUID) -> String {
        let suf = url.pathExtension.lowercased(), ext = ["md", "markdown", "mdx"].contains(suf) ? suf : "md"
        var stem = url.deletingPathExtension().lastPathComponent
        while stem.utf8.count > 120 {
            stem.removeLast()
        }
        return "\(stem.isEmpty ? "Document" : stem) Copy \(issuance.uuidString.prefix(8)).\(ext)"
    }

    static func validate(_ input: String) throws -> String {
        let nm = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !nm.isEmpty, nm.utf8.count <= 240, !nm.contains("/"), !nm.contains("\\"), !nm.contains(":"),
              !nm.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !nm.hasPrefix("."), WorkspaceRelativePath(spelling: nm) != nil,
              ["md", "markdown", "mdx"].contains((nm as NSString).pathExtension.lowercased())
        else { throw IOSConflictCopyFailure.invalidFilename }; return nm
    }
}

private enum IOSCopyOriginState: Equatable {
    case conflict(UInt64, UUID?, UUID?, IOSDocumentRevision?), unavailable(UInt64, IOSDocumentFailure)
    init?(_ state: IOSDocumentState?) {
        switch state {
        case let .conflict(gen, rec): self = .conflict(gen, rec?.recordID, rec?.operationID, rec?.revision)
        case let .unavailable(gen, why): self = .unavailable(gen, why)
        default: return nil
        }
    }
}

@MainActor private struct IOSConflictCopyOrigin {
    let draftID: UUID, handle: IOSDocumentHandle, bindingID: UUID, revision: IOSDocumentRevision
    let source: String, isDirty: Bool, editorGeneration: UInt64, grant: IOSWorkspaceGrant
    let grantWasCurrent: Bool, state: IOSCopyOriginState

    init(controller ctrl: Scene, draftID: UUID) throws {
        guard !ctrl.transitioning, !ctrl.isDisposed, !ctrl.isShuttingDown,
              let hdl = ctrl.handle, let bid = ctrl.bindingID, let gr = ctrl.currentGrant,
              let ed = ctrl.editor.captureSnapshot(), ed.bindingID == bid, ed.revision.documentID == hdl.identity,
              !ed.hasMarkedText, let st = IOSCopyOriginState(ctrl.documents.state(for: hdl.identity)),
              hdl.location.workspaceID == gr.workspaceID, ed.revision.version == hdl.session.version,
              ExactSourceText.matches(ed.document.text, hdl.session.text)
        else { throw IOSConflictCopyFailure.originChanged }
        if case let .conflict(gen, _, _, _) = st {
            guard ctrl.grantIsCurrent, gen == gr.accessGeneration, gen == hdl.location.accessGeneration,
                  ed.accessGeneration == gen else { throw IOSConflictCopyFailure.originChanged }
        }
        self.draftID = draftID; handle = hdl; bindingID = bid; revision = ed.revision; source = hdl.session.text
        isDirty = hdl.session.isDirty; editorGeneration = ed.accessGeneration; grant = gr
        grantWasCurrent = ctrl.grantIsCurrent; state = st
    }

    func verify(against ctrl: Scene, ownsTransition: Bool) throws {
        guard ctrl.transitioning == ownsTransition, !ctrl.isShuttingDown, !ctrl.isDisposed,
              ctrl.grantIsCurrent == grantWasCurrent, let cur = ctrl.handle, cur.identity == handle.identity,
              cur.session === handle.session, ctrl.bindingID == bindingID, grant.sameRoot(ctrl.currentGrant),
              Scene.sameLocation(cur.location, handle.location), cur.location.fileURL.isFileURL,
              handle.location.fileURL.isFileURL, cur.location.resourceID == handle.location.resourceID,
              ExactSourceText.matches(cur.location.fileURL.rawPath, handle.location.fileURL.rawPath),
              let ed = ctrl.editor.captureSnapshot(), ed.bindingID == bindingID,
              ed.revision.documentID == handle.identity, ed.accessGeneration == editorGeneration, !ed.hasMarkedText,
              IOSCopyOriginState(ctrl.documents.state(for: handle.identity)) == state
        else { throw IOSConflictCopyFailure.originChanged }
        guard ed.revision == revision, cur.session.version == revision.version, cur.session.isDirty == isDirty,
              ExactSourceText.matches(cur.session.text, source), ExactSourceText.matches(ed.document.text, source)
        else { throw IOSConflictCopyFailure.sourceChanged }
    }
}

private struct CopyDest { let grant: IOSWorkspaceGrant, lease: any IOSWorkspaceAccessLease, loc: IOSFileLocation }

@MainActor final class IOSConflictCopyCoordinator: ObservableObject {
    @Published private(set) var draft: IOSConflictCopyDraft?
    @Published private(set) var pickerRequest: IOSConflictCopyPickerRequest?
    @Published private(set) var isSaving = false
    @Published var notice: IOSConflictCopyNotice?
    @Published var validationNotice: IOSConflictCopyNotice?
    @Published private(set) var lastOutcome: IOSConflictCopyOutcome?

    private static let reasonMsg: [IOSConflictCopyFailure: String] = [
        .invalidFilename: "Use a single Markdown or MDX filename without folders.",
        .alreadyExists: "A file with that name already exists. Choose another name; no existing file was replaced.",
        .sourceChanged: "The document changed while saving the copy.",
        .originChanged: "The document or its access changed. Start Save a Copy again.",
        .destinationChanged: "Access to the selected folder changed. Select the folder again.",
        .cancelled: "Saving the copy was cancelled.", .unavailable: "The copy could not be confirmed.",
    ]

    private let controller: Scene; var onIdle: (() -> Void)?
    private var origin: IOSConflictCopyOrigin?, activePickerID: UUID?, issuedPicker: IOSConflictCopyPickerRequest?
    private var copyTask: Task<IOSConflictCopyOutcome, Never>?, awaitingDismissalID: UUID?, dismissedDraftID: UUID?
    private var pendingTerminalNotice: IOSConflictCopyNotice?
    init(controller: IOSDocumentSceneController) {
        self.controller = controller
    }

    @discardableResult func requestSaveCopy() -> Bool {
        guard draft == nil, !isSaving else { return false }
        awaitingDismissalID = nil; dismissedDraftID = nil; pendingTerminalNotice = nil; let id = UUID()
        do {
            let cap = try IOSConflictCopyOrigin(controller: controller, draftID: id)
            origin = cap; lastOutcome = nil; notice = nil; validationNotice = nil
            let nm = IOSConflictCopyFilename.suggested(for: cap.handle.location.fileURL, issuance: id)
            draft = .init(id: id, suggestedFilename: nm); return true
        } catch {
            let out = IOSConflictCopyOutcome.refused(.originChanged, copyMayExist: false)
            lastOutcome = out; notice = Self.makeNotice(out); return false
        }
    }

    func cancelDraft(_ id: UUID) {
        guard draft?.id == id, !isSaving else { return }
        pickerRequest = nil; issuedPicker = nil; origin = nil; draft = nil
        validationNotice = nil; lastOutcome = .cancelled; onIdle?()
    }

    func requestFolderPicker(draftID: UUID, filename: String) -> IOSConflictCopyPickerRequest? {
        guard !isSaving, pickerRequest == nil, let cap = origin, cap.draftID == draftID else { return nil }
        do {
            try validateOrigin(cap, ownsTransition: false); let nm = try IOSConflictCopyFilename.validate(filename)
            let req = IOSConflictCopyPickerRequest(id: UUID(), draftID: draftID, filename: nm)
            issuedPicker = req; pickerRequest = req; validationNotice = nil; return req
        } catch {
            let why = (error as? IOSConflictCopyFailure) ?? .originChanged
            lastOutcome = .refused(why, copyMayExist: false); validationNotice = Self
                .makeNotice(lastOutcome!); return nil
        }
    }

    func cancelPicker(_ id: UUID) {
        if issuedPicker?.id == id { pickerRequest = nil; issuedPicker = nil }
    }

    func pickerPresentationEnded(_ id: UUID) {
        if pickerRequest?.id == id { pickerRequest = nil }
    }

    func cancelInFlightCopy() {
        copyTask?.cancel()
    }

    @discardableResult func completePicker(_ req: IOSConflictCopyPickerRequest,
                                           urls: [URL]) -> Task<IOSConflictCopyOutcome, Never>?
    {
        guard let iss = issuedPicker, iss.id == req.id, iss.draftID == req.draftID,
              ExactSourceText.matches(iss.filename, req.filename), req.draftID == draft?.id,
              let cap = origin, cap.draftID == req.draftID, !isSaving else { return nil }
        pickerRequest = nil; issuedPicker = nil
        guard urls.count == 1, let url = urls.first, url.isFileURL else { return nil }
        isSaving = true; activePickerID = req.id
        let task = Task { @MainActor [self] in await performCopy(req, folder: url, cap: cap) }
        copyTask = task; return task
    }

    func nameSheetDidDismiss(_ draftID: UUID) {
        if draft?.id == draftID, isSaving { dismissedDraftID = draftID; return }
        guard awaitingDismissalID == draftID else { return }
        awaitingDismissalID = nil; dismissedDraftID = nil; notice = pendingTerminalNotice; pendingTerminalNotice = nil
    }

    private func performCopy(_ req: IOSConflictCopyPickerRequest, folder: URL,
                             cap: IOSConflictCopyOrigin) async -> IOSConflictCopyOutcome
    {
        var destGr: IOSWorkspaceGrant?, destLease: (any IOSWorkspaceAccessLease)?, ownsTrans = false, issued = false
        defer { finishCopy(destGr, destLease, ownsTransition: ownsTrans) }; let out: IOSConflictCopyOutcome
        do {
            let dst = try await openDest(folder, req.filename, cap, &destGr, &destLease)
            try controller.beginTransition(); ownsTrans = true; controller.updateEditorAccess(); controller.publish()
            let check = {
                try self.validateOrigin(cap, ownsTransition: true); try self.validateDest(dst.grant, lease: dst.lease)
            }
            try check(); issued = true
            let rcpt = try await controller.documents.saveCopy(cap.handle.identity, destination: dst.loc,
                                                               lease: dst.lease)
            try Task.checkCancellation(); try check()
            guard rcpt.revision == cap.revision, ExactSourceText.matches(rcpt.savedText, cap.source),
                  Scene.sameLocation(rcpt.location, dst.loc), rcpt.location.fileURL.isFileURL,
                  ExactSourceText.matches(rcpt.location.fileURL.rawPath, dst.loc.fileURL.rawPath)
            else { throw IOSConflictCopyFailure.sourceChanged }; out = .saved(filename: req.filename)
        } catch { out = .refused(Self.classify(error), copyMayExist: issued) }
        lastOutcome = out; let unavail = if case .unavailable = origin?.state { true } else { false }
        pendingTerminalNotice = Self.makeNotice(out, sourceUnavailable: unavail); return out
    }

    private func openDest(_ folder: URL, _ name: String, _ cap: IOSConflictCopyOrigin,
                          _ grSlot: inout IOSWorkspaceGrant?,
                          _ leaseSlot: inout (any IOSWorkspaceAccessLease)?) async throws -> CopyDest
    {
        let chk = { try Task.checkCancellation(); try self.validateOrigin(cap, ownsTransition: false) }
        try chk(); let gr = try await controller.openDestinationFolder(folder)
        guard gr.workspaceID != cap.grant.workspaceID else { throw IOSConflictCopyFailure.destinationChanged }
        grSlot = gr; try chk()
        guard gr.scope == .directory, gr.rootURL.isFileURL, ExactSourceText.matches(gr.rootURL.rawPath, folder.rawPath)
        else { throw IOSConflictCopyFailure.destinationChanged }
        let lease = try controller.workspace.acquireLease(for: gr); leaseSlot = lease
        let tree = try await controller.workspace.refresh(gr); try chk(); try validateDest(gr, lease: lease)
        guard tree.workspaceID == gr.workspaceID, tree.accessGeneration == gr.accessGeneration
        else { throw IOSConflictCopyFailure.destinationChanged }
        guard !Scene.flatten(tree.entries).contains(where: { ExactSourceText.matches($0.location.relativePath, name) })
        else { throw IOSConflictCopyFailure.alreadyExists }
        let loc = IOSFileLocation(workspaceID: gr.workspaceID, accessGeneration: gr.accessGeneration,
                                  relativePath: name, fileURL: gr.rootURL.appendingPathComponent(name), resourceID: nil)
        return .init(grant: gr, lease: lease, loc: loc)
    }

    private func finishCopy(_ gr: IOSWorkspaceGrant?, _ lease: (any IOSWorkspaceAccessLease)?, ownsTransition: Bool) {
        lease?.release(); if let gr { _ = controller.workspace.invalidate(gr.workspaceID) }
        if ownsTransition { controller.finishTransition() }
        let doneID = draft?.id; activePickerID = nil; copyTask = nil; isSaving = false; pickerRequest = nil
        issuedPicker = nil; awaitingDismissalID = doneID; validationNotice = nil; draft = nil; origin = nil; onIdle?()
        if let id = doneID, dismissedDraftID == id { nameSheetDidDismiss(id) }
    }

    private func validateOrigin(_ cap: IOSConflictCopyOrigin, ownsTransition: Bool) throws {
        guard draft?.id == cap.draftID, !isSaving || activePickerID != nil else {
            throw IOSConflictCopyFailure.originChanged
        }
        try cap.verify(against: controller, ownsTransition: ownsTransition)
    }

    private func validateDest(_ gr: IOSWorkspaceGrant, lease: any IOSWorkspaceAccessLease) throws {
        guard !lease.isReleased, gr.scope == .directory, gr.sameRoot(lease.grant) else {
            throw IOSConflictCopyFailure.destinationChanged
        }
        try controller.workspace.acquireLease(for: gr).release()
    }

    private static func classify(_ err: Error) -> IOSConflictCopyFailure {
        if let err = err as? IOSConflictCopyFailure { return err }; if err is CancellationError { return .cancelled }
        if let doc = err as? IOSDocumentFailure {
            if doc == .sourceChanged { return .sourceChanged }; if case let .access(acc) = doc { return classify(acc) }
        }
        guard let ws = err as? IOSWorkspaceFailure else { return .unavailable }
        return ws == .alreadyExists ? .alreadyExists
            : ((ws == .grantChanged || ws == .permissionDenied) ? .destinationChanged : .unavailable)
    }

    private static func makeNotice(_ out: IOSConflictCopyOutcome,
                                   sourceUnavailable: Bool = false) -> IOSConflictCopyNotice?
    {
        switch out {
        case let .saved(filename):
            let tail = sourceUnavailable
                ? "The original is still unavailable. Your current text is retained. " +
                "Open the saved copy from Files to continue."
                : "The original document still has a conflict. Your text and any existing recovery draft " +
                "are retained. Use Reload only when you want to replace the editor text with the file on disk."
            return .init(title: "Copy Saved", message: "Saved \(filename). \(tail)")
        case .cancelled: return nil
        case let .refused(reason, mayExist):
            let suf = mayExist ? " A copy may contain the earlier text; inspect the selected folder." : ""
            return .init(title: "Copy Not Confirmed", message: (reasonMsg[reason] ?? "") + suf +
                " Your current text and the original document state are retained.")
        }
    }
}

struct IOSCloudVersionPicker: View {
    private struct PickerState {
        var review: IOSCloudVersionReview?, selected: IOSCloudVersionChoice?, confirming = false, applying = false
        var applyTask: Task<Void, Never>?, error: String?, refresh = UUID()
    }

    let documentID: IOSDocumentIdentity, load: (IOSDocumentIdentity) async throws -> IOSCloudVersionReview
    let apply: (UUID, IOSCloudVersionReview) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var st = PickerState()

    var body: some View {
        let dialogMsg = "Your current editor text will be kept in Recovered Drafts. " +
            "The other listed iCloud versions will be marked resolved."
        NavigationStack {
            List {
                if let error = st.error {
                    Text(error).foregroundStyle(.red); Button("Read Versions Again") { st.refresh = UUID() }
                } else if let review = st.review {
                    ForEach(Array(review.choices.enumerated()), id: \.element.id) { idx, ver in
                        Button { st.selected = ver } label: { HStack {
                            VStack(alignment: .leading) {
                                Text(ver.isCurrent ? "Current iCloud Version" : "Conflicting Version \(idx)")
                                if let dev = ver.device { Text(dev).font(.caption) }
                                if let dt = ver.date { Text(dt.formatted()).font(.caption) }
                            }; Spacer(); if st.selected?.id == ver.id { Image(systemName: "checkmark") }
                        } }.accessibilityAddTraits(st.selected?.id == ver.id ? .isSelected : [])
                    }
                    if let sel = st.selected {
                        Section("Preview") {
                            Text(sel.source.isEmpty ? "(Empty document)" : String(sel.source.prefix(4000)))
                                .font(.body.monospaced())
                            if sel.source.prefix(4001).count > 4000 {
                                NavigationLink("Read Full Version") {
                                    ScrollView {
                                        Text(sel.source).font(.body.monospaced()).textSelection(.enabled).padding()
                                    }
                                    .navigationTitle("Version Contents")
                                }
                            }
                        }; Button("Keep This Version") { st.confirming = true }
                    }
                } else { ProgressView("Reading versions…") }
            }.disabled(st.applying).navigationTitle("iCloud Versions").interactiveDismissDisabled(st.applying)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(st.applying)
                    }
                }
                .confirmationDialog("Use this version for the original document?", isPresented: $st.confirming) {
                    Button("Use Selected Version", role: .destructive) {
                        guard let rv = st.review, let sel = st.selected, !st.applying else { return }
                        st.applying = true; st.applyTask?.cancel()
                        st.applyTask = Task {
                            defer { st.applying = false; st.applyTask = nil }
                            do { try await apply(sel.id, rv); dismiss() } catch {
                                if !Task.isCancelled { st.error = IOSOperationFeedback.message(for: error) }
                            }
                        }
                    }
                } message: { Text(dialogMsg) }
        }.onDisappear { st.applyTask?.cancel(); st.applyTask = nil }.task(id: st.refresh) {
            st.review = nil; st.selected = nil; st.error = nil
            do { let loaded = try await load(documentID); try Task.checkCancellation(); st.review = loaded } catch {
                if !Task.isCancelled { st.error = IOSOperationFeedback.message(for: error) }
            }
        }
    }
}

struct IOSConflictCopyPresenter: View {
    @ObservedObject var coordinator: IOSConflictCopyCoordinator
    @State private var presentedDraftID: UUID?
    @State private var filename = ""

    var body: some View {
        let cp = coordinator, draftB = Binding.onNil({ cp.draft }, { cp.draft.map { cp.cancelDraft($0.id) } })
        let noticeB = Binding.ios({ cp.draft == nil && cp.notice != nil }, { if !$0 { cp.notice = nil } })
        let valB = Binding.isSome({ cp.validationNotice }, { cp.validationNotice = nil })
        let note = "A copy keeps the original conflict and recovery draft. Existing files are never replaced."
        Color.clear.frame(width: 0, height: 0).sheet(item: draftB, onDismiss: {
            if let id = presentedDraftID { cp.nameSheetDidDismiss(id) }; presentedDraftID = nil
        }, content: { dr in
            let pickB = Binding.onNil(
                { cp.pickerRequest },
                { cp.pickerRequest.map { cp.pickerPresentationEnded($0.id) } }
            )
            let empty = filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            NavigationStack {
                Form {
                    Section("Copy Filename") {
                        TextField("Markdown or MDX filename", text: $filename).textInputAutocapitalization(.never)
                            .autocorrectionDisabled().iosID("conflict-copy.filename"); Text(note).font(.footnote)
                    }
                    Section {
                        Button("Choose Folder and Save Copy") { _ = cp.requestFolderPicker(
                            draftID: dr.id,
                            filename: filename
                        ) }
                        .iosID("conflict-copy.choose-folder").keyboardShortcut(.defaultAction)
                        .disabled(empty || cp.isSaving)
                        if cp.isSaving { ProgressView("Saving Copy…").iosID("conflict-copy.progress") }
                    }
                }.disabled(cp.isSaving).navigationTitle("Save a Copy").toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { cp.cancelDraft(dr.id) }.disabled(cp.isSaving).keyboardShortcut(.cancelAction)
                    }
                }
            }.onAppear { presentedDraftID = dr.id; filename = dr.suggestedFilename }
                .interactiveDismissDisabled(cp.isSaving).sheet(item: pickB) { req in
                    IOSProductionDocumentPicker(contentTypes: [.folder]) { urls in
                        if urls.isEmpty { cp.cancelPicker(req.id) } else { _ = cp.completePicker(req, urls: urls) }
                    }
                }.iosOKAlert(title: cp.validationNotice?.title ?? "", message: cp.validationNotice?.message,
                             isPresented: valB, onDismiss: { cp.validationNotice = nil })
        }).iosOKAlert(title: cp.notice?.title ?? "", message: cp.notice?.message,
                      isPresented: noticeB, onDismiss: { cp.notice = nil })
    }
}
