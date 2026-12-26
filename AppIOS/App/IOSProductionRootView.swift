import SwiftUI
import UIKit

/// The scene owns one runtime. SwiftUI body/layout updates cannot reconstruct
/// the editor, document store, access service, or web view.
struct IOSProductionRootView: View {
    @StateObject private var launch = IOSProductionLaunch()
    @StateObject private var preferences = IOSAppPreferences()

    var body: some View {
        if let runtime = launch.runtime {
            IOSProductionSceneView(runtime: runtime, preferences: preferences)
                .environment(\.plainsongPreferences, preferences)
        } else {
            ContentUnavailableView {
                Label("Couldn't Start Plainsong", systemImage: "exclamationmark.triangle")
            } description: {
                Text(launch.failure ?? "The editor is unavailable.")
            }
        }
    }
}

@MainActor
private final class IOSProductionLaunch: ObservableObject {
    let runtime: IOSProductionRuntime?
    let failure: String?

    init() {
        do {
            runtime = try IOSProductionComposition.makeProduction()
            failure = nil
        } catch {
            runtime = nil
            failure = "The editing services could not be created. Close and reopen the app."
        }
    }
}

private struct IOSProductionSceneView: View {
    @ObservedObject var runtime: IOSProductionRuntime
    @ObservedObject var preferences: IOSAppPreferences
    @ObservedObject var authoring: IOSAuthoringController
    @ObservedObject var recents: IOSRecentPresentationController
    @ObservedObject var exporter: IOSDocumentExportController
    @ObservedObject var performanceProbe: IOSPerformanceProbe
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @State private var presentedRecentID: UUID?

    init(runtime: IOSProductionRuntime, preferences: IOSAppPreferences) {
        self.runtime = runtime
        self.preferences = preferences
        _authoring = ObservedObject(wrappedValue: runtime.authoring)
        _recents = ObservedObject(wrappedValue: runtime.recentPresentation)
        _exporter = ObservedObject(wrappedValue: runtime.exporter)
        _performanceProbe = ObservedObject(wrappedValue: runtime.performanceProbe)
    }

    var body: some View {
        IOSShellRootView(scene: runtime.scene, recovery: runtime.recovery)
            .environment(\.plainsongPerformanceProbe, performanceProbe)
            .overlay(alignment: .top) {
                if performanceProbe.isPanelPresented {
                    IOSPerformanceProbePanel(probe: performanceProbe)
                }
            }
            .background {
                if let conflictCopy = runtime.conflictCopy {
                    IOSConflictCopyPresenter(coordinator: conflictCopy)
                }
            }
            .background {
                IOSWindowSceneDisconnectAnchor { runtime.observeSceneDisconnection($0) }
                    .frame(width: 0, height: 0)
            }
            .confirmationDialog("Open", isPresented: $runtime.showOpenChoices, titleVisibility: .visible) {
                Button("Open Markdown File") { runtime.requestPicker(scope: .singleFile) }
                Button("Open Folder") { runtime.requestPicker(scope: .directory) }
                Button("Cancel", role: .cancel) {}
            }
            .sheet(item: Binding(get: { runtime.pickerRequest }, set: { value in
                if value == nil, let request = runtime.pickerRequest {
                    runtime.pickerPresentationEnded(request.id)
                }
            })) { request in
                IOSProductionDocumentPicker(request: request) { urls in
                    runtime.completePicker(request, urls: urls)
                }
            }
            .sheet(isPresented: $recents.isPresented, onDismiss: {
                recents.didDismiss(presentedRecentID)
                presentedRecentID = nil
            }) {
                if let presenter = recents.presenter, let id = recents.presentationID {
                    NavigationStack {
                        IOSRecentAccessList(presenter: presenter)
                            .onAppear {
                                if recents.didAppear(id) {
                                    presentedRecentID = id
                                }
                            }
                            .toolbar {
                                ToolbarItem(placement: .topBarTrailing) {
                                    Button("Done") { recents.isPresented = false }
                                }
                            }
                    }
                }
            }
            .sheet(item: $authoring.linkDraft) { draft in
                NavigationStack {
                    IOSAuthoringLinkSheet(controller: authoring, editor: runtime.editor, draft: draft)
                        .padding()
                        .navigationTitle("Insert Link")
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("Cancel") { authoring.linkDraft = nil }
                            }
                        }
                }
                .presentationDetents([.medium])
            }
            .onAppear {
                runtime.setSceneActive(scenePhase == .active)
                runtime.startObserving()
                runtime.apply(preferences, colorScheme: colorScheme)
            }
            .onDisappear { runtime.stopObserving() }
            .onChange(of: scenePhase) { _, phase in runtime.setSceneActive(phase == .active) }
            .onChange(of: colorScheme) { _, scheme in
                runtime.apply(preferences, colorScheme: scheme)
            }
            .onChange(of: preferences.generation) { _, _ in
                runtime.apply(preferences, colorScheme: colorScheme)
            }
            .onChange(of: exporter.status) { _, status in
                runtime.scene.exportStatus = status
            }
            .fileExporter(
                isPresented: $exporter.isPresented,
                document: exporter.file,
                contentType: exporter.contentType,
                defaultFilename: exporter.filename
            ) { result in
                exporter.finishPresentation(result)
            }
            .onOpenURL { url in Task { await runtime.openURL(url) } }
    }
}

/// Open in place. Scope lifetime, bookmarks and coordinated I/O belong to the
/// existing access service/UIDocument, rather than this presentation adapter.
struct IOSProductionDocumentPicker: UIViewControllerRepresentable {
    let request: IOSProductionPickerRequest
    let onURLs: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: request.contentTypes, asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_: UIDocumentPickerViewController, context _: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onURLs: onURLs)
    }

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let onURLs: ([URL]) -> Void
        private var delivered = false

        init(onURLs: @escaping ([URL]) -> Void) {
            self.onURLs = onURLs
        }

        func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            deliver(urls)
        }

        func documentPickerWasCancelled(_: UIDocumentPickerViewController) {
            deliver([])
        }

        private func deliver(_ urls: [URL]) {
            guard !delivered else { return }
            delivered = true
            onURLs(urls)
        }
    }
}

/// A root can disappear for a sheet or adaptive layout. Only this view's actual
/// UIWindowScene disconnect notification retires the provider graph.
struct IOSWindowSceneDisconnectAnchor: UIViewRepresentable {
    let bind: (UIWindowScene) -> Void

    func makeUIView(context _: Context) -> SceneView {
        SceneView(bind: bind)
    }

    func updateUIView(_ view: SceneView, context _: Context) {
        view.bind = bind
        view.bindCurrentScene()
    }

    final class SceneView: UIView {
        var bind: (UIWindowScene) -> Void

        init(bind: @escaping (UIWindowScene) -> Void) {
            self.bind = bind
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            nil
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            bindCurrentScene()
        }

        func bindCurrentScene() {
            if let scene = window?.windowScene {
                bind(scene)
            }
        }
    }
}

/// Observes this view's `UIWindowScene` disconnection without creating a
/// NotificationCenter retain cycle. `runtime` owns this observer until terminal
/// shutdown; when disconnection fires, the disconnect task retains its async
/// callback until bounded shutdown retries complete.
@MainActor
final class IOSWindowSceneDisconnectObserver {
    private weak var scene: UIWindowScene?
    private nonisolated(unsafe) var token: (any NSObjectProtocol)?
    private var disconnectTask: Task<Void, Never>?
    private let onDisconnect: @MainActor () async -> Void

    init(onDisconnect: @escaping @MainActor () async -> Void) {
        self.onDisconnect = onDisconnect
    }

    deinit {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func bind(to scene: UIWindowScene) {
        guard self.scene !== scene else { return }
        stop()
        self.scene = scene
        token = NotificationCenter.default.addObserver(
            forName: UIScene.didDisconnectNotification, object: scene, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.disconnectTask == nil else { return }
                let callback = self.onDisconnect
                self.disconnectTask = Task { await callback() }
            }
        }
    }

    func stop() {
        disconnectTask?.cancel()
        disconnectTask = nil
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
        token = nil
        scene = nil
    }
}
