import Combine
import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WorkspaceKitIOS

@MainActor extension Binding {
    static func ios(_ get: @escaping @MainActor () -> Value, _ set: @escaping @MainActor (Value) -> Void) -> Self {
        Binding(get: get, set: set)
    }

    static func onNil<T>(_ get: @escaping @MainActor () -> T?, _ clear: @escaping @MainActor () -> Void) -> Binding<T?>
        where Value == T?
    {
        Binding<T?>(get: get, set: { if $0 == nil { clear() } })
    }

    static func isSome(_ get: @escaping @MainActor () -> (some Any)?,
                       _ clear: @escaping @MainActor () -> Void) -> Binding<Bool> where Value == Bool
    {
        Binding<Bool>(get: { get() != nil }, set: { if !$0 { clear() } })
    }
}

@MainActor struct IOSModalPresentationGate {
    private(set) var presentationID: UUID?, hasAppeared = false

    mutating func begin(isPresented: Bool) -> UUID? {
        if presentationID != nil, !isPresented, !hasAppeared { presentationID = nil }
        guard presentationID == nil else { return nil }
        let id = UUID(); presentationID = id; hasAppeared = false; return id
    }

    @discardableResult mutating func didAppear(_ id: UUID, isPresented: Bool) -> Bool {
        guard isPresented, presentationID == id else { return false }; hasAppeared = true; return true
    }

    mutating func finishDismiss(_ id: UUID?, requireAppeared: Bool) -> UUID? {
        guard let id, presentationID == id, !requireAppeared || hasAppeared else { return nil }
        presentationID = nil; hasAppeared = false; return id
    }

    mutating func retireIfUnpresented() -> Bool {
        guard !hasAppeared, presentationID != nil else { return false }; presentationID = nil; return true
    }
}

@main struct PlainsongIOSApp: App {
    var body: some Scene {
        WindowGroup { IOSProductionRootView() }
    }
}

struct IOSProductionRootView: View {
    @StateObject private var launch = Launch()
    @StateObject private var prefs = IOSAppPreferences()

    var body: some View {
        if let rt = launch.runtime {
            IOSProductionSceneView(rt: rt, prefs: prefs, auth: rt.authoring, rec: rt.recentPresentation,
                                   exp: rt.exporter, prb: rt.performanceProbe)
                .environment(\.plainsongPreferences, prefs)
        } else {
            ContentUnavailableView("Couldn't Start Plainsong", systemImage: "exclamationmark.triangle",
                                   description: Text(
                                       "The editing services could not be created. Close and reopen the app."
                                   ))
        }
    }

    @MainActor private final class Launch: ObservableObject {
        let runtime = try? IOSProductionComposition.makeProduction()
    }
}

private struct IOSProductionSceneView: View {
    @ObservedObject var rt: IOSProductionRuntime
    @ObservedObject var prefs: IOSAppPreferences
    @ObservedObject var auth: IOSAuthoringController
    @ObservedObject var rec: IOSRecentPresentationController
    @ObservedObject var exp: IOSDocumentExportController
    @ObservedObject var prb: IOSPerformanceProbe
    @Environment(\.scenePhase) private var phase
    @Environment(\.colorScheme) private var scheme
    @State private var recentID: UUID?

    var body: some View {
        let endPick: @MainActor () -> Void = { if let id = rt.pickerRequest?.id { rt.pickerPresentationEnded(id) } }
        IOSShellRootView(scene: rt.scene, recovery: rt.recovery).environment(\.plainsongPerformanceProbe, prb)
            .overlay(alignment: .top) { if prb.isPanelPresented { IOSPerformanceProbePanel(probe: prb) } }
            .background {
                if let cp = rt.conflictCopy { IOSConflictCopyPresenter(coordinator: cp) }
                SceneDisconnectAnchor { rt.observeDisconnect($0) }.frame(width: 0, height: 0)
            }
            .confirmationDialog("Open", isPresented: $rt.showOpenChoices, titleVisibility: .visible) {
                Button("Open Markdown File") { rt.requestPicker(scope: .singleFile) }
                Button("Open Folder") { rt.requestPicker(scope: .directory) }; Button("Cancel", role: .cancel) {}
            }
            .sheet(item: Binding.onNil({ rt.pickerRequest }, endPick)) { req in
                IOSProductionDocumentPicker(contentTypes: req.contentTypes) { rt.completePicker(req, urls: $0) }
            }
            .sheet(isPresented: $rec.isPresented, onDismiss: { rec.didDismiss(recentID); recentID = nil }, content: {
                if let pr = rec.presenter, let id = rec.presentationID {
                    NavigationStack {
                        IOSRecentAccessList(presenter: pr)
                            .onAppear { if rec.didAppear(id) { recentID = id } }
                            .iosToolbarDone { rec.isPresented = false }
                    }
                }
            })
            .sheet(item: $auth.linkDraft) { dr in
                NavigationStack {
                    VStack(alignment: .leading, spacing: 12) {
                        if dr.collectsLabel {
                            TextField("Label", text: .ios({ auth.linkDraft?.label ?? "" }, auth.setLinkLabel))
                                .textFieldStyle(.roundedBorder).accessibilityLabel("Link label")
                        }
                        TextField("URL", text: .ios({ auth.linkDraft?.url ?? "" }, auth.setLinkURL))
                            .iosPlainField().keyboardType(.URL).textContentType(.URL).accessibilityLabel("Link URL")
                        iosBtn("Add Link", prominent: true, fill: true) { auth.confirmLink(using: rt.editor) }
                            .accessibilityLabel("Add Link")
                        if !auth.statusMessage.isEmpty {
                            Text(auth.statusMessage).iosMuted(.callout).iosWrap().accessibilityLabel(auth.statusMessage)
                        }
                    }.padding().navigationTitle("Insert Link").iosToolbarDone("Cancel") { auth.linkDraft = nil }
                }.presentationDetents([.medium])
            }
            .onAppear { rt.setSceneActive(phase == .active); rt.startObserving(); rt.apply(prefs, colorScheme: scheme) }
            .onDisappear { rt.stopObserving() }.onChange(of: phase) { _, ph in rt.setSceneActive(ph == .active) }
            .onChange(of: scheme) { _, sc in rt.apply(prefs, colorScheme: sc) }
            .onChange(of: prefs.generation) { _, _ in rt.apply(prefs, colorScheme: scheme) }
            .onChange(of: exp.status) { _, st in rt.scene.exportStatus = st }
            .onOpenURL { url in Task { await rt.openURL(url) } }
            .fileExporter(isPresented: $exp.isPresented, document: exp.file, contentType: exp.contentType,
                          defaultFilename: exp.filename, onCompletion: { exp.finishPresentation($0) })
    }
}

struct IOSProductionDocumentPicker: UIViewControllerRepresentable {
    let contentTypes: [UTType]; var asCopy = false; let onURLs: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let pk = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: asCopy)
        pk.allowsMultipleSelection = false; pk.delegate = context.coordinator
        pk.presentationController?.delegate = context.coordinator; return pk
    }

    func updateUIViewController(_: UIDocumentPickerViewController, context _: Context) {}
    func makeCoordinator() -> Coordinator {
        Coordinator(onURLs: onURLs)
    }

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        private let onURLs: ([URL]) -> Void; private var done = false
        init(onURLs: @escaping ([URL]) -> Void) {
            self.onURLs = onURLs
        }

        func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if !done { done = true; onURLs(urls) }
        }

        func documentPickerWasCancelled(_: UIDocumentPickerViewController) {
            if !done { done = true; onURLs([]) }
        }

        func presentationControllerDidDismiss(_: UIPresentationController) {
            if !done { done = true; onURLs([]) }
        }
    }
}

private struct SceneDisconnectAnchor: UIViewRepresentable {
    let bind: (UIWindowScene) -> Void
    func makeUIView(context _: Context) -> SceneView {
        let vw = SceneView(); vw.bind = bind; vw.isUserInteractionEnabled = false; return vw
    }

    func updateUIView(_ view: SceneView, context _: Context) {
        view.bind = bind; if let sc = view.window?.windowScene { bind(sc) }
    }

    final class SceneView: UIView {
        var bind: ((UIWindowScene) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow(); if let sc = window?.windowScene { bind?(sc) }
        }
    }
}

@MainActor protocol IOSRecentWorkspaceAccess: AnyObject {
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
    let id: UUID, displayName: String, scope: IOSWorkspaceScope, status: IOSRecentWorkspaceStatus
}

@MainActor final class IOSRecentAccessPresenter: ObservableObject {
    @Published private(set) var rows: [IOSRecentAccessRow] = []
    @Published private(set) var openingRecordID: UUID?
    @Published private(set) var isBusy = false
    @Published private(set) var errorMessage: String?

    private let access: any IOSRecentWorkspaceAccess, openRecent: @MainActor (UUID) async throws -> Void
    private let chooseAgain: @MainActor (IOSWorkspaceScope) -> Void, didOpen: @MainActor (IOSWorkspaceScope) -> Void
    private var operation: Task<Void, Never>?, operationID: UUID?, epoch: UInt64 = 0

    init(access: any IOSRecentWorkspaceAccess, openRecent: @escaping @MainActor (UUID) async throws -> Void,
         chooseAgain: @escaping @MainActor (IOSWorkspaceScope) -> Void,
         didOpen: @escaping @MainActor (IOSWorkspaceScope) -> Void)
    {
        self.access = access; self.openRecent = openRecent; self.chooseAgain = chooseAgain
        self.didOpen = didOpen; reload()
    }

    func reload() {
        rows = access.recentItems().map {
            .init(id: $0.recordID, displayName: $0.displayName, scope: $0.scope, status: $0.status)
        }
        if let id = openingRecordID, !rows.contains(where: { $0.id == id }) { cancelPendingOpen() }
    }

    func open(recordID: UUID) {
        guard !isBusy, let row = rows.first(where: { $0.id == recordID }), row.status == .available else { return }
        let (tok, capEp) = (UUID(), epoch); operationID = tok; openingRecordID = recordID
        isBusy = true; errorMessage = nil
        operation = Task { @MainActor [weak self] in
            guard let self else { return }; var ok = false
            do {
                try Task.checkCancellation(); try await openRecent(recordID)
                ok = !Task.isCancelled && epoch == capEp && operationID == tok
            } catch is CancellationError {} catch {
                if !Task.isCancelled, epoch == capEp, operationID == tok {
                    errorMessage = IOSOperationFeedback.message(for: error)
                }
            }
            guard operationID == tok else { return }
            operation = nil; operationID = nil; openingRecordID = nil; isBusy = false; reload()
            if ok, epoch == capEp, rows.contains(where: { $0.id == recordID }) { didOpen(row.scope) }
        }
    }

    func chooseAgain(recordID: UUID) {
        guard !isBusy, let row = rows.first(where: { $0.id == recordID }) else { return }
        epoch &+= 1; errorMessage = nil; chooseAgain(row.scope)
    }

    func removeRecord(recordID: UUID) {
        guard rows.contains(where: { $0.id == recordID }) else { return }
        if openingRecordID == recordID { cancelPendingOpen() }; access.removeRecent(recordID: recordID); reload()
    }

    func cancelPendingOpen() {
        epoch &+= 1; operation?.cancel(); openingRecordID = nil
    }
}

@MainActor final class IOSRecentPresentationController: ObservableObject {
    @Published var isPresented = false
    @Published private(set) var presenter: IOSRecentAccessPresenter?
    var gate = IOSModalPresentationGate()
    var presentationID: UUID? {
        gate.presentationID
    }

    var isActive: Bool {
        gate.presentationID != nil
    }

    private var pending: (() -> Void)?, reselectionScope: () -> IOSWorkspaceScope = { .singleFile }
    weak var runtime: IOSProductionRuntime?

    func install(access: any IOSRecentWorkspaceAccess, openRecent: @escaping @MainActor (UUID) async throws -> Void,
                 reselectionScope: @escaping () -> IOSWorkspaceScope)
    {
        guard presenter == nil, let rt = runtime else { return }; self.reselectionScope = reselectionScope
        let ch: @MainActor (IOSWorkspaceScope) -> Void = { [weak self] sc in
            if self?.isActive == true, self?.isPresented == true { _ = self?.redirectPicker(sc) }
        }
        let op: @MainActor (IOSWorkspaceScope) -> Void = { [weak self, weak rt] sc in
            guard let self, isActive, isPresented else { return }
            pending = { if sc == .singleFile { rt?.scene.navigateToDocument() } else { rt?.scene.navigationPath = [] } }
            isPresented = false
        }
        presenter = .init(access: access, openRecent: openRecent, chooseAgain: ch, didOpen: op)
        rt.scene.surfaces.showRecentWorkspaces = { [weak self] in self?.present() }
        rt.scene.surfaces.reselectUnavailableWorkspace = { [weak self] in
            if let self { runtime?.requestPicker(scope: self.reselectionScope()) }
        }
    }

    func present() {
        if !isPresented, gate.retireIfUnpresented() {
            pending = nil; runtime?.restoreCommandFocusAfterReadOnlyPresentation()
        }
        guard !isActive, let rt = runtime, rt.canStartModal, !rt.showOpenChoices,
              rt.recovery?.isPresented != true, rt.conflictCopy?.draft == nil, rt.conflictCopy?.isSaving != true,
              let pres = presenter, !pres.isBusy, gate.begin(isPresented: isPresented) != nil else { return }
        rt.prepareForReadOnlyPresentation(); pres.reload(); pending = nil; isPresented = true
    }

    @discardableResult func didAppear(_ id: UUID) -> Bool {
        gate.didAppear(id, isPresented: isPresented)
    }

    func redirectPicker(_ scope: IOSWorkspaceScope) -> Bool {
        presenter?.cancelPendingOpen(); guard isActive else { return false }
        guard gate.hasAppeared else {
            pending = nil; isPresented = false; _ = gate.retireIfUnpresented()
            runtime?.restoreCommandFocusAfterReadOnlyPresentation(); return false
        }
        pending = { [weak runtime] in runtime?.requestPicker(scope: scope) }; isPresented = false; return true
    }

    func didDismiss(_ id: UUID?) {
        guard gate.finishDismiss(id, requireAppeared: false) != nil else { return }
        presenter?.cancelPendingOpen(); let comp = pending; pending = nil; comp?()
        runtime?.restoreCommandFocusAfterReadOnlyPresentation()
    }

    func cancel() {
        presenter?.cancelPendingOpen(); pending = nil; isPresented = false
        if !gate.hasAppeared { _ = gate.retireIfUnpresented(); runtime?.restoreCommandFocusAfterReadOnlyPresentation() }
    }
}

struct IOSRecentAccessList: View {
    @ObservedObject var presenter: IOSRecentAccessPresenter

    var body: some View {
        List {
            if let err = presenter.errorMessage { Text(err).foregroundStyle(.secondary) }
            if presenter.rows.isEmpty { Text("No Recent Files or Folders").foregroundStyle(.secondary) }
            ForEach(presenter.rows) { row in
                let st = "\(row.scope == .directory ? "Folder" : "File") · " +
                    (row.status == .available ? "Available" : "Choose Again Required")
                let btns = Group {
                    Button { presenter.chooseAgain(recordID: row.id) } label: {
                        Text("Choose Again").frame(minHeight: 44).contentShape(Rectangle())
                    }.disabled(presenter.isBusy).accessibilityLabel("Choose \(row.displayName) again")
                    Button(role: .destructive) { presenter.removeRecord(recordID: row.id) } label: {
                        Text("Remove Record").frame(minHeight: 44).contentShape(Rectangle())
                    }.accessibilityHint("Remove this recent item from the list. The file or folder is kept.")
                }
                VStack(alignment: .leading, spacing: 8) {
                    Button { presenter.open(recordID: row.id) } label: {
                        Label(row.displayName, systemImage: row.scope == .directory ? "folder" : "doc.text")
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                    }.disabled(presenter.isBusy || row.status != .available).iosID("recent.open.\(row.id.uuidString)")
                    Text(st).iosMuted()
                    ViewThatFits(in: .horizontal) { HStack(spacing: 12) { btns }; VStack(
                        alignment: .leading,
                        spacing: 4
                    ) { btns } }
                    if presenter.openingRecordID == row.id { ProgressView("Opening…") }
                }.padding(.vertical, 4).buttonStyle(.borderless).accessibilityElement(children: .contain)
            }
        }.navigationTitle("Recent Files and Folders").onAppear { presenter.reload() }
            .onDisappear { presenter.cancelPendingOpen() }
    }
}
