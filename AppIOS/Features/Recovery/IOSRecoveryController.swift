import Combine
import Foundation
import SwiftUI
import WorkspaceKitIOS

@MainActor
struct IOSRecoveryPickerRequest: Identifiable {
    let id = UUID()
    let capture: IOSRecoveryRestoreCapture
    let presentationID: UUID
}

@MainActor
final class IOSRecoveryController: ObservableObject {
    typealias Restore = @MainActor (
        IOSRecoveryRestoreCapture, URL, @escaping @MainActor () -> Bool
    ) async throws -> Void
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
    var onRestored: (() -> Void)?
    var onPresent: (() -> Void)?
    var onDismissed: (() -> Void)?

    private let list: @MainActor () async -> IOSRecoveryList
    private let load: @MainActor (UUID) async throws -> IOSRecoveryRecord
    private let capture: @MainActor (IOSRecoveryRecord) throws -> IOSRecoveryRestoreCapture
    private let restore: Restore
    private let discardHandler: Discard?
    private var readID = UUID()
    private var activeRestoreID: UUID?
    private var restoreTask: Task<Void, Never>?
    private var gate = IOSModalPresentationGate()
    private var restoredPresentationID: UUID?

    var presentationID: UUID? {
        gate.presentationID
    }

    var canDiscard: Bool {
        discardHandler != nil
    }

    init(
        list: @escaping @MainActor () async -> IOSRecoveryList,
        load: @escaping @MainActor (UUID) async throws -> IOSRecoveryRecord,
        capture: @escaping @MainActor (IOSRecoveryRecord) throws -> IOSRecoveryRestoreCapture,
        restore: @escaping Restore,
        discard: Discard? = nil
    ) {
        self.list = list
        self.load = load
        self.capture = capture
        self.restore = restore
        discardHandler = discard
    }

    func present() {
        guard !isRestoring, gate.begin(isPresented: isPresented) != nil else { return }
        onPresent?()
        restoredPresentationID = nil
        isPresented = true
    }

    @discardableResult
    func didAppear(_ id: UUID) -> Bool {
        gate.didAppear(id, isPresented: isPresented)
    }

    func didDismiss(_ id: UUID?) {
        guard let dismissed = gate.finishDismiss(id, requireAppeared: true) else { return }
        let restored = restoredPresentationID == dismissed
        restoredPresentationID = nil
        readID = UUID()
        isLoading = false
        cancelPicker()
        if restored { onRestored?() }
        onDismissed?()
    }

    func refresh() async {
        guard !isRestoring else { return }
        let request = beginRead()
        let result = await list()
        guard readID == request else { return }
        records = result.records
            .map { (record: $0, name: Self.filename($0)) }
            .sorted {
                if !$0.name.utf8.elementsEqual($1.name.utf8) {
                    return $0.name.utf8.lexicographicallyPrecedes($1.name.utf8)
                }
                if $0.record.revisionVersion != $1.record.revisionVersion {
                    return $0.record.revisionVersion > $1.record.revisionVersion
                }
                return $0.record.recordID.uuidString < $1.record.recordID.uuidString
            }
            .map(\.record)
        corruptCount = result.corruptNames.count
        isLoading = false
    }

    func discard(_ record: IOSRecoveryRecord) async {
        guard let discardHandler, !isRestoring, !isDiscarding else { return }
        cancelPicker()
        isDiscarding = true
        errorMessage = nil
        defer { isDiscarding = false }
        do {
            try await discardHandler(record)
            if detail?.recordID == record.recordID { detail = nil }
            await refresh()
        } catch {
            errorMessage = "This recovery draft could not be discarded."
        }
    }

    func select(_ recordID: UUID) async {
        guard !isRestoring else { return }
        let request = beginRead()
        do {
            let record = try await load(recordID)
            guard readID == request else { return }
            guard record.recordID == recordID else { throw IOSRecoveryDiscardError.corrupt }
            detail = record
        } catch {
            guard readID == request else { return }
            errorMessage = "This recovery draft could not be read. Other drafts and your open document are retained."
        }
        isLoading = false
    }

    private func beginRead() -> UUID {
        cancelPicker()
        let request = UUID()
        readID = request
        detail = nil
        errorMessage = nil
        isLoading = true
        return request
    }

    func backToList() {
        guard !isRestoring else { return }
        readID = UUID()
        isLoading = false
        detail = nil
        errorMessage = nil
        cancelPicker()
    }

    func requestRestore() {
        guard isPresented, let presentationID, !isRestoring, pickerRequest == nil, let detail else { return }
        do {
            let request = try IOSRecoveryPickerRequest(capture: capture(detail), presentationID: presentationID)
            activeRestoreID = request.id
            pickerRequest = request
            errorMessage = nil
        } catch {
            errorMessage = "Finish the current edit or document operation, then try restoring again."
        }
    }

    func cancelPicker() {
        activeRestoreID = nil
        pickerRequest = nil
    }

    func pickerPresentationEnded() {
        pickerRequest = nil
    }

    func dismiss() {
        readID = UUID()
        isLoading = false
        restoreTask?.cancel()
        restoreTask = nil
        cancelPicker()
        restoredPresentationID = nil
        isPresented = false
        _ = gate.retireIfUnpresented()
    }

    @discardableResult
    func completePicker(_ request: IOSRecoveryPickerRequest, urls: [URL]) -> Task<Void, Never>? {
        guard activeRestoreID == request.id, presentationID == request.presentationID, !isRestoring else { return nil }
        pickerRequest = nil
        guard urls.count == 1, let folder = urls.first else {
            activeRestoreID = nil
            return nil
        }
        isRestoring = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                isRestoring = false
                restoreTask = nil
                if activeRestoreID == request.id { activeRestoreID = nil }
            }
            let isCurrent: @MainActor () -> Bool = { [weak self] in
                self?.activeRestoreID == request.id && self?.presentationID == request.presentationID
            }
            do {
                try await restore(request.capture, folder, isCurrent)
                guard !Task.isCancelled, isCurrent() else { return }
                restoredPresentationID = request.presentationID
                isPresented = false
            } catch {
                guard !Task.isCancelled, isCurrent() else { return }
                errorMessage = Self.message(for: error)
            }
        }
        restoreTask = task
        return task
    }

    static func filename(_ record: IOSRecoveryRecord) -> String {
        ((String(bytes: record.relativePathUTF8, encoding: .utf8) ?? "") as NSString).lastPathComponent
    }

    private static func message(for error: Error) -> String {
        if error is IOSRecoveryCreatedFileRefreshFailure {
            return "The restored file was created and is retained. Only the Files list could not refresh. " +
                "Close Recovered Drafts and use Refresh in Files; select its folder again if access changed. " +
                "No new restore is needed. Your original file and recovery draft are retained."
        }
        if let failure = error as? IOSRecoveryRestoreFailure {
            let previous = failure.previousDocumentClosed
                ? "Your previous document was safely closed and its folder is no longer open."
                : "Your previous folder is no longer open."
            return "The restore could not finish. \(previous) " +
                "This restore did not overwrite the previous file or remove the recovery draft. " +
                "Close Recovered Drafts and use Open to reopen the previous file or folder, " +
                "or try restoring into another folder."
        }
        switch error as? IOSDocumentFailure {
        case .access(.alreadyExists):
            return "A restored file with this name already exists. Choose another folder; nothing was overwritten."
        case .closeFailed, .conflict:
            return "Resolve the open document before restoring. Its edits and this recovery draft are retained."
        case .sourceChanged, .documentChanged:
            return "The open document or recovery draft changed. Review it and start Restore as New File again."
        default:
            return "The restore could not finish. Your recovery draft is retained. Check folder access and try again."
        }
    }
}

struct IOSRecoveryEntry: View {
    @ObservedObject var controller: IOSRecoveryController
    @State private var presentedID: UUID?

    var body: some View {
        Button { controller.present() } label: {
            Label("Recovered Drafts", systemImage: "clock.arrow.circlepath").frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityIdentifier("plainsong.ios.recovery.open")
        .sheet(
            isPresented: $controller.isPresented,
            onDismiss: {
                controller.didDismiss(presentedID)
                presentedID = nil
            },
            content: sheetBody
        )
    }

    @ViewBuilder
    private func sheetBody() -> some View {
        if let id = controller.presentationID {
            IOSRecoveryView(controller: controller)
                .interactiveDismissDisabled(controller.isRestoring)
                .onAppear { if controller.didAppear(id) { presentedID = id } }
        }
    }
}

private struct IOSRecoveryView: View {
    @ObservedObject var controller: IOSRecoveryController
    @State private var confirmingDiscard: IOSRecoveryRecord?

    var body: some View {
        NavigationStack {
            Group {
                if let record = controller.detail { detail(record) } else { draftList }
            }
            .navigationTitle("Recovered Drafts")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { controller.isPresented = false }.disabled(controller.isRestoring)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let error = controller.errorMessage {
                    Text(error).font(.callout).padding().accessibilityIdentifier("plainsong.ios.recovery.error")
                }
            }
        }
        .task { await controller.refresh() }
        .sheet(item: Binding(
            get: { controller.pickerRequest },
            set: { if $0 == nil { controller.pickerPresentationEnded() } }
        )) { request in
            IOSProductionDocumentPicker(request: IOSProductionPickerRequest(scope: .directory)) {
                controller.completePicker(request, urls: $0)
            }
        }
    }

    private var draftList: some View {
        List {
            if controller.isLoading { ProgressView("Reading recovery drafts…") }
            if controller.records.isEmpty, !controller.isLoading {
                Text("No recovered drafts. Drafts kept after an interrupted save appear here.")
            }
            if controller.corruptCount > 0 {
                Text("\(controller.corruptCount) recovery record(s) could not be read. They were kept for recovery.")
                    .foregroundStyle(.secondary)
            }
            ForEach(controller.records, id: \.recordID) { record in
                Button { Task { await controller.select(record.recordID) } } label: {
                    VStack(alignment: .leading) {
                        Text(Self.title(record))
                        Text("Draft version \(record.revisionVersion) · \(Self.reason(record.reason))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 44)
                }
            }
            Button("Refresh") { Task { await controller.refresh() } }
        }
    }

    private func detail(_ record: IOSRecoveryRecord) -> some View {
        let busy = controller.isRestoring || controller.isDiscarding
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Button("Back to Drafts", action: controller.backToList).disabled(controller.isRestoring)
                Text(Self.title(record)).font(.headline)
                Text("Read-only draft. Restore creates a new file in your chosen folder and keeps this recovery draft.")
                    .font(.callout)
                Text(record.source).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("plainsong.ios.recovery.source")
                Button("Restore as New File", action: controller.requestRestore)
                    .buttonStyle(.borderedProminent).disabled(busy)
                    .accessibilityIdentifier("plainsong.ios.recovery.restore")
                if controller.canDiscard {
                    Button("Discard Draft", role: .destructive) { confirmingDiscard = record }
                        .buttonStyle(.bordered).disabled(busy).accessibilityIdentifier("plainsong.ios.recovery.discard")
                }
                if controller.isRestoring {
                    ProgressView("Restoring…")
                } else if controller.isDiscarding {
                    ProgressView("Discarding…")
                }
            }
            .padding()
        }
        .confirmationDialog(
            "Discard this recovery draft?",
            isPresented: Binding(get: { confirmingDiscard != nil }, set: { if !$0 { confirmingDiscard = nil } }),
            presenting: confirmingDiscard
        ) { target in
            Button("Discard Draft", role: .destructive) {
                confirmingDiscard = nil
                Task { await controller.discard(target) }
            }
        } message: { _ in
            Text("This permanently removes the recovered draft. Your saved files are unchanged.")
        }
    }

    private static func title(_ record: IOSRecoveryRecord) -> String {
        let name = IOSRecoveryController.filename(record)
        return name.isEmpty ? "Recovered draft" : name
    }

    private static func reason(_ reason: IOSRecoveryReason) -> String {
        switch reason {
        case .externalConflict: "File changed elsewhere"
        case .backgroundDeadline: "Interrupted background save"
        case .closeIncomplete: "Document could not close"
        case .saveIndeterminate: "Save could not be confirmed"
        }
    }
}
