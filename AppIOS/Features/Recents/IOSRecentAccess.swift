import Combine
import Foundation
import SwiftUI
import WorkspaceKitIOS

@MainActor
protocol IOSRecentWorkspaceAccess: AnyObject {
    var workspaceProvider: any IOSWorkspaceAccessProviding { get }
    func recentItems() -> [IOSRecentWorkspaceItem]
    func restoreRecent(recordID: UUID) async throws -> IOSWorkspaceGrant
    func removeRecent(recordID: UUID)
}

extension IOSWorkspaceAccessService: IOSRecentWorkspaceAccess {
    var workspaceProvider: any IOSWorkspaceAccessProviding {
        self
    }
}

struct IOSRecentAccessRow: Identifiable, Equatable {
    let id: UUID
    let displayName: String
    let scope: IOSWorkspaceScope
    let status: IOSRecentWorkspaceStatus

    var detail: String {
        "\(scope == .directory ? "Folder" : "File") · \(status == .available ? "Available" : "Choose Again Required")"
    }
}

@MainActor
final class IOSRecentAccessPresenter: ObservableObject {
    @Published private(set) var rows: [IOSRecentAccessRow] = []
    @Published private(set) var openingRecordID: UUID?
    @Published private(set) var isBusy = false
    @Published private(set) var errorMessage: String?

    private let access: any IOSRecentWorkspaceAccess
    private let openRecent: @MainActor (UUID) async throws -> Void
    private let chooseAgain: @MainActor (IOSWorkspaceScope) -> Void
    private let didOpen: @MainActor (IOSWorkspaceScope) -> Void
    private var operation: Task<Void, Never>?
    private var operationID: UUID?
    private var epoch: UInt64 = 0

    init(
        access: any IOSRecentWorkspaceAccess,
        openRecent: @escaping @MainActor (UUID) async throws -> Void,
        chooseAgain: @escaping @MainActor (IOSWorkspaceScope) -> Void,
        didOpen: @escaping @MainActor (IOSWorkspaceScope) -> Void
    ) {
        self.access = access
        self.openRecent = openRecent
        self.chooseAgain = chooseAgain
        self.didOpen = didOpen
        reload()
    }

    func reload() {
        rows = access.recentItems().map {
            IOSRecentAccessRow(id: $0.recordID, displayName: $0.displayName, scope: $0.scope, status: $0.status)
        }
        if let openingRecordID, !rows.contains(where: { $0.id == openingRecordID }) { cancelPendingOpen() }
    }

    func open(recordID: UUID) {
        guard !isBusy, let row = rows.first(where: { $0.id == recordID }), row.status == .available else { return }
        let token = UUID()
        let capturedEpoch = epoch
        operationID = token
        openingRecordID = recordID
        isBusy = true
        errorMessage = nil
        operation = Task { @MainActor [weak self] in
            guard let self else { return }
            var succeeded = false
            do {
                try Task.checkCancellation()
                try await openRecent(recordID)
                succeeded = !Task.isCancelled && epoch == capturedEpoch && operationID == token
            } catch is CancellationError {} catch {
                if !Task.isCancelled, epoch == capturedEpoch, operationID == token {
                    errorMessage = IOSOperationFeedback.message(for: error)
                }
            }
            guard operationID == token else { return }
            operation = nil
            operationID = nil
            openingRecordID = nil
            isBusy = false
            reload()
            if succeeded, epoch == capturedEpoch, rows.contains(where: { $0.id == recordID }) { didOpen(row.scope) }
        }
    }

    func chooseAgain(recordID: UUID) {
        guard !isBusy, let row = rows.first(where: { $0.id == recordID }) else { return }
        epoch &+= 1
        errorMessage = nil
        chooseAgain(row.scope)
    }

    func removeRecord(recordID: UUID) {
        guard rows.contains(where: { $0.id == recordID }) else { return }
        if openingRecordID == recordID { cancelPendingOpen() }
        access.removeRecent(recordID: recordID)
        reload()
    }

    func cancelPendingOpen() {
        epoch &+= 1
        operation?.cancel()
        openingRecordID = nil
    }
}

@MainActor
final class IOSRecentPresentationController: ObservableObject {
    @Published var isPresented = false
    @Published private(set) var presenter: IOSRecentAccessPresenter?
    private var gate = IOSModalPresentationGate()

    var isActive: Bool {
        gate.isActive
    }

    var presentationID: UUID? {
        gate.presentationID
    }

    private enum Completion { case picker(IOSWorkspaceScope), document, files }
    private weak var runtime: IOSProductionRuntime?
    private var pendingCompletion: Completion?
    private var reselectionScope: () -> IOSWorkspaceScope = { .singleFile }

    func bind(to runtime: IOSProductionRuntime) {
        self.runtime = runtime
    }

    func install(
        access: any IOSRecentWorkspaceAccess,
        openRecent: @escaping @MainActor (UUID) async throws -> Void,
        reselectionScope: @escaping () -> IOSWorkspaceScope
    ) {
        guard presenter == nil, let runtime else { return }
        self.reselectionScope = reselectionScope
        presenter = IOSRecentAccessPresenter(
            access: access, openRecent: openRecent,
            chooseAgain: { [weak self] in self?.chooseAgain(scope: $0) },
            didOpen: { [weak self] in self?.opened(scope: $0) }
        )
        runtime.scene.surfaces.showRecentWorkspaces = { [weak self] in self?.present() }
        runtime.scene.surfaces.reselectUnavailableWorkspace = { [weak self] in
            guard let self else { return }
            self.runtime?.requestPicker(scope: self.reselectionScope())
        }
    }

    func present() {
        if !isPresented, gate.retireIfUnpresented() {
            pendingCompletion = nil
            runtime?.restoreCommandFocusAfterReadOnlyPresentation()
        }
        guard !isActive, let runtime, runtime.canPresentRecentItems, let presenter, !presenter.isBusy else { return }
        guard gate.begin(isPresented: isPresented) != nil else { return }
        runtime.prepareForReadOnlyPresentation()
        presenter.reload()
        pendingCompletion = nil
        isPresented = true
    }

    func redirectPickerUntilDismissed(scope: IOSWorkspaceScope) -> Bool {
        presenter?.cancelPendingOpen()
        guard isActive else { return false }
        guard gate.hasAppeared else {
            retireUnpresentedRequest()
            return false
        }
        pendingCompletion = .picker(scope)
        isPresented = false
        return true
    }

    @discardableResult
    func didAppear(_ id: UUID) -> Bool {
        gate.didAppear(id, isPresented: isPresented)
    }

    func didDismiss(_ id: UUID?) {
        guard gate.finishDismiss(id, requireAppeared: false) != nil else { return }
        presenter?.cancelPendingOpen()
        let completion = pendingCompletion
        pendingCompletion = nil
        guard let runtime else { return }
        switch completion {
        case let .picker(scope): runtime.requestPicker(scope: scope)
        case .document: runtime.scene.navigateToDocument()
        case .files: runtime.scene.navigationPath = []
        case nil: break
        }
        runtime.restoreCommandFocusAfterReadOnlyPresentation()
    }

    func cancel() {
        presenter?.cancelPendingOpen()
        pendingCompletion = nil
        isPresented = false
        if !gate.hasAppeared { retireUnpresentedRequest() }
    }

    private func retireUnpresentedRequest() {
        pendingCompletion = nil
        isPresented = false
        _ = gate.retireIfUnpresented()
        runtime?.restoreCommandFocusAfterReadOnlyPresentation()
    }

    private func chooseAgain(scope: IOSWorkspaceScope) {
        if isActive, isPresented { _ = redirectPickerUntilDismissed(scope: scope) }
    }

    private func opened(scope: IOSWorkspaceScope) {
        guard isActive, isPresented else { return }
        pendingCompletion = scope == .singleFile ? .document : .files
        isPresented = false
    }
}

struct IOSRecentAccessList: View {
    @ObservedObject var presenter: IOSRecentAccessPresenter

    var body: some View {
        List {
            if let error = presenter.errorMessage { Text(error).foregroundStyle(.secondary) }
            if presenter.rows.isEmpty { Text("No Recent Files or Folders").foregroundStyle(.secondary) }
            ForEach(presenter.rows) { row in
                VStack(alignment: .leading, spacing: 8) {
                    Button { presenter.open(recordID: row.id) } label: {
                        Label(row.displayName, systemImage: row.scope == .directory ? "folder" : "doc.text")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .disabled(presenter.isBusy || row.status != .available)
                    .accessibilityIdentifier("plainsong.ios.recent.open.\(row.id.uuidString)")
                    Text(row.detail).font(.caption).foregroundStyle(.secondary)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { rowButtons(row) }
                        VStack(alignment: .leading, spacing: 4) { rowButtons(row) }
                    }
                    if presenter.openingRecordID == row.id { ProgressView("Opening…") }
                }
                .padding(.vertical, 4)
                .buttonStyle(.borderless)
                .accessibilityElement(children: .contain)
            }
        }
        .navigationTitle("Recent Files and Folders")
        .onAppear { presenter.reload() }
        .onDisappear { presenter.cancelPendingOpen() }
    }

    @ViewBuilder
    private func rowButtons(_ row: IOSRecentAccessRow) -> some View {
        Button { presenter.chooseAgain(recordID: row.id) } label: {
            Text("Choose Again").frame(minHeight: 44).contentShape(Rectangle())
        }
        .disabled(presenter.isBusy)
        .accessibilityLabel("Choose \(row.displayName) again")
        Button(role: .destructive) { presenter.removeRecord(recordID: row.id) } label: {
            Text("Remove Record").frame(minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityHint("Remove this recent item from the list. The file or folder is kept.")
    }
}
