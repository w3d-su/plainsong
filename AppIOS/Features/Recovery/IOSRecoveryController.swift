import Combine
import Foundation
import SwiftUI
import WorkspaceKitIOS

@MainActor struct IOSRecoveryPickerRequest: Identifiable {
    let id = UUID(); let capture: IOSRecoveryRestoreCapture, presentationID: UUID
}

@MainActor final class IOSRecoveryController: ObservableObject {
    typealias Restore = @MainActor (IOSRecoveryRestoreCapture, URL, @escaping @MainActor () -> Bool) async throws
        -> Void
    typealias Discard = @MainActor (IOSRecoveryRecord) async throws -> Void

    @Published var isPresented = false
    @Published private(set) var records: [IOSRecoveryRecord] = []
    @Published private(set) var corruptCount = 0
    @Published private(set) var detail: IOSRecoveryRecord?
    @Published private(set) var isLoading = false
    @Published private(set) var isRestoring = false
    @Published private(set) var isDiscarding = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var pickerRequest: IOSRecoveryPickerRequest?
    var onRestored: (() -> Void)?, onPresent: (() -> Void)?, onDismissed: (() -> Void)?

    private let list: @MainActor () async -> IOSRecoveryList, load: @MainActor (UUID) async throws -> IOSRecoveryRecord
    private let capture: @MainActor (IOSRecoveryRecord) throws -> IOSRecoveryRestoreCapture
    private let restore: Restore, discardHandler: Discard?
    private var readID = UUID(), activeRestoreID: UUID?, restoreTask: Task<Void, Never>?
    private var gate = IOSModalPresentationGate(), restoredPresentationID: UUID?
    var presentationID: UUID? {
        gate.presentationID
    }

    var canDiscard: Bool {
        discardHandler != nil
    }

    init(list: @escaping @MainActor () async -> IOSRecoveryList,
         load: @escaping @MainActor (UUID) async throws -> IOSRecoveryRecord,
         capture: @escaping @MainActor (IOSRecoveryRecord) throws -> IOSRecoveryRestoreCapture,
         restore: @escaping Restore, discard: Discard? = nil)
    {
        self.list = list; self.load = load; self.capture = capture; self.restore = restore; discardHandler = discard
    }

    func present() {
        guard !isRestoring, gate.begin(isPresented: isPresented) != nil else { return }
        onPresent?(); restoredPresentationID = nil; isPresented = true
    }

    @discardableResult func didAppear(_ id: UUID) -> Bool {
        gate.didAppear(id, isPresented: isPresented)
    }

    func didDismiss(_ id: UUID?) {
        guard let dismissed = gate.finishDismiss(id, requireAppeared: true) else { return }
        let restored = restoredPresentationID == dismissed; restoredPresentationID = nil
        readID = UUID(); isLoading = false; cancelPicker(); if restored { onRestored?() }; onDismissed?()
    }

    func refresh() async {
        guard !isRestoring else { return }; let req = resetRead(loading: true)
        let res = await list(); guard readID == req else { return }
        records = res.records.map { ($0, Self.filename($0)) }.sorted {
            if !$0.1.utf8.elementsEqual($1.1.utf8) { return $0.1.utf8.lexicographicallyPrecedes($1.1.utf8) }
            if $0.0.revisionVersion != $1.0.revisionVersion { return $0.0.revisionVersion > $1.0.revisionVersion }
            return $0.0.recordID.uuidString < $1.0.recordID.uuidString
        }.map(\.0); corruptCount = res.corruptNames.count; isLoading = false
    }

    func discard(_ rec: IOSRecoveryRecord) async {
        guard let discardHandler, !isRestoring, !isDiscarding else { return }
        cancelPicker(); isDiscarding = true; errorMessage = nil; defer { isDiscarding = false }
        do {
            try await discardHandler(rec); if detail?.recordID == rec.recordID { detail = nil }; await refresh()
        } catch { errorMessage = "This recovery draft could not be discarded." }
    }

    func select(_ recordID: UUID) async {
        guard !isRestoring else { return }; let req = resetRead(loading: true)
        do {
            let rec = try await load(recordID); guard readID == req else { return }
            guard rec.recordID == recordID else { throw IOSRecoveryDiscardError.corrupt }; detail = rec
        } catch {
            guard readID == req else { return }
            errorMessage = "This recovery draft could not be read. Other drafts and your open document are retained."
        }
        isLoading = false
    }

    func requestRestore() {
        guard isPresented, let pid = presentationID, !isRestoring, pickerRequest == nil, let detail else { return }
        do {
            let req = try IOSRecoveryPickerRequest(capture: capture(detail), presentationID: pid)
            activeRestoreID = req.id; pickerRequest = req; errorMessage = nil
        } catch { errorMessage = "Finish the current edit or document operation, then try restoring again." }
    }

    func cancelPicker() {
        activeRestoreID = nil; pickerRequest = nil
    }

    func pickerPresentationEnded() {
        pickerRequest = nil
    }

    func dismiss() {
        readID = UUID(); isLoading = false; restoreTask?.cancel(); restoreTask = nil
        cancelPicker(); restoredPresentationID = nil; isPresented = false; _ = gate.retireIfUnpresented()
    }

    @discardableResult func completePicker(_ req: IOSRecoveryPickerRequest, urls: [URL]) -> Task<Void, Never>? {
        guard activeRestoreID == req.id, presentationID == req.presentationID, !isRestoring else { return nil }
        pickerRequest = nil; guard urls.count == 1, let dir = urls.first else { activeRestoreID = nil; return nil }
        isRestoring = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { isRestoring = false; restoreTask = nil; if activeRestoreID == req.id { activeRestoreID = nil } }
            let isCur: @MainActor () -> Bool = { [weak self] in
                self?.activeRestoreID == req.id && self?.presentationID == req.presentationID
            }
            do {
                try await restore(req.capture, dir, isCur); guard !Task.isCancelled, isCur() else { return }
                restoredPresentationID = req.presentationID; isPresented = false
            } catch { if !Task.isCancelled, isCur() { errorMessage = Self.message(for: error) } }
        }
        restoreTask = task; return task
    }

    static func filename(_ rec: IOSRecoveryRecord) -> String {
        ((String(bytes: rec.relativePathUTF8, encoding: .utf8) ?? "") as NSString).lastPathComponent
    }

    @discardableResult func resetRead(loading: Bool) -> UUID {
        cancelPicker(); let req = UUID(); readID = req; detail = nil; errorMessage = nil
        isLoading = loading; return req
    }

    private static func message(for error: Error) -> String {
        if error is IOSRecoveryCreatedFileRefreshFailure {
            return "The restored file was created and is retained. Only the Files list could not refresh. " +
                "Close Recovered Drafts and use Refresh in Files; select its folder again if access changed. " +
                "No new restore is needed. Your original file and recovery draft are retained."
        }
        if let fail = error as? IOSRecoveryRestoreFailure {
            let prev = fail.previousDocumentClosed
                ? "Your previous document was safely closed and its folder is no longer open."
                : "Your previous folder is no longer open."
            return "The restore could not finish. \(prev) This restore did not overwrite the previous file or " +
                "remove the recovery draft. Close Recovered Drafts and use Open to reopen the previous file or " +
                "folder, or try restoring into another folder."
        }
        return switch error as? IOSDocumentFailure {
        case .access(.alreadyExists):
            "A restored file with this name already exists. Choose another folder; nothing was overwritten."
        case .closeFailed, .conflict:
            "Resolve the open document before restoring. Its edits and this recovery draft are retained."
        case .sourceChanged, .documentChanged:
            "The open document or recovery draft changed. Review it and start Restore as New File again."
        default: "The restore could not finish. Your recovery draft is retained. Check folder access and try again."
        }
    }
}

struct IOSRecoveryEntry: View {
    private static let reasonMap: [IOSRecoveryReason: String] = [
        .externalConflict: "File changed elsewhere", .backgroundDeadline: "Interrupted background save",
        .closeIncomplete: "Document could not close", .saveIndeterminate: "Save could not be confirmed",
    ]
    @ObservedObject var controller: IOSRecoveryController
    @State private var presentedID: UUID?
    @State private var confirmingDiscard: IOSRecoveryRecord?

    var body: some View {
        let ct = controller
        Button { ct.present() } label: {
            Label("Recovered Drafts", systemImage: "clock.arrow.circlepath").frame(minWidth: 44, minHeight: 44)
        }.iosID("recovery.open").sheet(isPresented: $controller.isPresented, onDismiss: {
            ct.didDismiss(presentedID); presentedID = nil
        }, content: {
            if let id = ct.presentationID {
                NavigationStack {
                    Group {
                        if let rec = ct.detail { detail(rec) } else {
                            List {
                                if ct.isLoading { ProgressView("Reading recovery drafts…") }
                                if ct.records.isEmpty, !ct.isLoading {
                                    Text("No recovered drafts. Drafts kept after an interrupted save appear here.")
                                }
                                if ct.corruptCount > 0 {
                                    Text("\(ct.corruptCount) recovery record(s) could not be read. " +
                                        "They were kept for recovery.").foregroundStyle(.secondary)
                                }
                                ForEach(ct.records, id: \.recordID) { rec in
                                    let nm = IOSRecoveryController.filename(rec)
                                    Button { Task { await ct.select(rec.recordID) } } label: {
                                        VStack(alignment: .leading) {
                                            Text(nm.isEmpty ? "Recovered draft" : nm)
                                            let rsn = Self.reasonMap[rec.reason] ?? ""
                                            Text("Draft version \(rec.revisionVersion) · \(rsn)").iosMuted()
                                        }.frame(minHeight: 44)
                                    }
                                }
                                Button("Refresh") { Task { await ct.refresh() } }
                            }
                        }
                    }.navigationTitle("Recovered Drafts")
                        .iosToolbarDone(disabled: ct.isRestoring) { ct.isPresented = false }
                        .safeAreaInset(edge: .bottom) {
                            if let err = ct.errorMessage { Text(err).font(.callout).padding().iosID("recovery.error") }
                        }
                }.task { await ct.refresh() }.interactiveDismissDisabled(ct.isRestoring)
                    .onAppear { if ct.didAppear(id) { presentedID = id } }
                    .sheet(item: .onNil({ ct.pickerRequest }, { ct.pickerPresentationEnded() })) { req in
                        IOSProductionDocumentPicker(contentTypes: [.folder]) { ct.completePicker(req, urls: $0) }
                    }
            }
        })
    }

    private func detail(_ rec: IOSRecoveryRecord) -> some View {
        let ct = controller, busy = ct.isRestoring || ct.isDiscarding, nm = IOSRecoveryController.filename(rec)
        let discB = Binding.isSome({ confirmingDiscard }, { confirmingDiscard = nil })
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Button("Back to Drafts") { if !ct.isRestoring { ct.resetRead(loading: false) } }
                    .disabled(ct.isRestoring)
                Text(nm.isEmpty ? "Recovered draft" : nm).font(.headline)
                Text("Read-only draft. Restore creates a new file in your chosen folder and keeps this recovery draft.")
                    .font(.callout)
                Text(rec.source).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).iosID("recovery.source")
                Button("Restore as New File", action: ct.requestRestore).buttonStyle(.borderedProminent)
                    .disabled(busy).iosID("recovery.restore")
                if ct.canDiscard {
                    Button("Discard Draft", role: .destructive) { confirmingDiscard = rec }.buttonStyle(.bordered)
                        .disabled(busy).iosID("recovery.discard")
                }
                if ct.isRestoring { ProgressView("Restoring…") } else if ct.isDiscarding {
                    ProgressView("Discarding…")
                }
            }.padding()
        }.confirmationDialog("Discard this recovery draft?", isPresented: discB, presenting: confirmingDiscard) { tgt in
            Button("Discard Draft", role: .destructive) {
                confirmingDiscard = nil; Task { await ct.discard(tgt) }
            }
        } message: { _ in Text("This permanently removes the recovered draft. Your saved files are unchanged.") }
    }
}
