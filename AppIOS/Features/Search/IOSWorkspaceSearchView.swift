import MarkdownCore
import SwiftUI
import WorkspaceCore
import WorkspaceKitIOS

extension IOSShellSceneState {
    var canSearchWorkspace: Bool {
        guard chrome.hasWorkspace else { return false }
        guard let currentGrant = surfaces.currentGrant else { return true }
        guard let grant = currentGrant(), let tree = workspaceSnapshot,
              grant.workspaceID == tree.workspaceID, grant.accessGeneration == tree.accessGeneration
        else { return false }
        return grant.scope == .directory
    }

    func presentWorkspaceSearch() {
        if canSearchWorkspace { present(.workspaceSearch) }
    }

    func refreshWorkspaceSearch() {
        workspaceSearch.scheduleSearch(environment: workspaceSearchEnvironment(), immediate: true)
    }

    func updateWorkspaceSearchQuery(_ query: String) {
        workspaceSearch.scheduleSearch(query: query, environment: workspaceSearchEnvironment())
    }

    func updateWorkspaceSearchCase(_ value: TextSearchCaseSensitivity) {
        workspaceSearch.scheduleSearch(
            caseSensitivity: value,
            environment: workspaceSearchEnvironment(),
            immediate: true
        )
    }

    func updateWorkspaceSearchWholeWord(_ value: Bool) {
        workspaceSearch.scheduleSearch(wholeWord: value, environment: workspaceSearchEnvironment(), immediate: true)
    }

    func openWorkspaceSearchHit(_ hit: IOSWorkspaceSearchHit, in section: IOSWorkspaceSearchSection) {
        // One activation at a time: a repeated tap does not open the file twice.
        guard workspaceSearchActivation == nil else { return }
        let location = section.location
        workspaceSearchActivation = Task { @MainActor in
            defer { self.workspaceSearchActivation = nil }
            await self.activateWorkspaceSearch(hit, location: location)
        }
    }

    private func activateWorkspaceSearch(_ hit: IOSWorkspaceSearchHit, location: IOSFileLocation) async {
        isActivatingWorkspaceSearch = true
        defer { isActivatingWorkspaceSearch = false }
        if !(sceneSnapshot.document.map { sameWorkspacePath($0.location, location) } ?? false) {
            do {
                try await facade.openSelectedURL(location.fileURL, scope: .singleFile)
            } catch is CancellationError {
                return
            } catch {
                presentedError = IOSShellError(
                    title: "Couldn't Open Match", message: IOSOperationFeedback.message(for: error)
                )
                return
            }
        }
        guard let stored = sceneSnapshot.document, sameWorkspacePath(stored.location, location),
              let editor = currentEditor, let snapshot = editor.captureSnapshot(),
              snapshot.revision.documentID == stored.revision.documentID
        else {
            workspaceSearch.report("The match could not be selected.")
            return
        }
        let source = snapshot.document.text as NSString
        guard NSMaxRange(hit.range) <= source.length, source.substring(with: hit.range) == hit.matchedText else {
            workspaceSearch.report("The file changed before the match could be selected.")
            return
        }
        guard editor.reveal(hit.range, expected: snapshot.revision) else {
            workspaceSearch.report("The match could not be selected.")
            return
        }
        dismissPresentation()
        navigateToDocument()
    }

    func workspaceSearchEnvironment() -> IOSWorkspaceSearchEnvironment {
        let grant = surfaces.currentGrant?()
        let tree = workspaceSnapshot
        let scope: IOSWorkspaceScope? = (grant != nil && tree != nil && grant?.workspaceID == tree?.workspaceID &&
            grant?.accessGeneration == tree?.accessGeneration) ? grant?.scope : nil
        let open: IOSWorkspaceSearchOpenDocument? = {
            guard let stored = sceneSnapshot.document, let tree, stored.location.workspaceID == tree.workspaceID else {
                return nil
            }
            let text = (editorSnapshot?.revision.documentID == stored.revision.documentID
                ? editorSnapshot?.document.text : nil) ?? stored.document.text
            return IOSWorkspaceSearchOpenDocument(
                workspaceID: stored.location.workspaceID, relativePath: stored.location.relativePath, text: text
            )
        }()
        return IOSWorkspaceSearchEnvironment(
            scope: scope, entries: tree?.entries ?? [], openDocument: open,
            read: surfaces.readWorkspaceDocument ?? { _ in throw IOSWorkspaceFailure.unavailable },
            beginSession: surfaces.beginWorkspaceSearchSession
        )
    }
}

struct IOSWorkspaceSearchSheet: View {
    @ObservedObject var scene: IOSShellSceneState
    @ObservedObject private var search: IOSWorkspaceSearchController
    @FocusState private var queryFocused: Bool

    init(scene: IOSShellSceneState) {
        self.scene = scene
        _search = ObservedObject(wrappedValue: scene.workspaceSearch)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                queryControls
                Text(search.statusText)
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(search.statusText)
                    .accessibilityIdentifier("plainsong.ios.search.status")
                results
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .navigationTitle("Search in Workspace")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { scene.dismissPresentation() }.frame(minHeight: 44)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onAppear {
            queryFocused = true
            scene.refreshWorkspaceSearch()
        }
    }

    private var queryControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Find in folder", text: Binding(
                get: { search.queryText }, set: { scene.updateWorkspaceSearchQuery($0) }
            ))
            .textFieldStyle(.roundedBorder)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)
            .focused($queryFocused)
            .accessibilityLabel("Find in folder")
            .accessibilityIdentifier("plainsong.ios.search.query")
            .onSubmit { scene.refreshWorkspaceSearch() }
            Picker("Case", selection: Binding(
                get: { search.caseSensitivity }, set: { scene.updateWorkspaceSearchCase($0) }
            )) {
                Text("Smart").tag(TextSearchCaseSensitivity.smart)
                Text("Sensitive").tag(TextSearchCaseSensitivity.sensitive)
                Text("Insensitive").tag(TextSearchCaseSensitivity.insensitive)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Search case")
            Toggle("Whole Word", isOn: Binding(
                get: { search.wholeWord }, set: { scene.updateWorkspaceSearchWholeWord($0) }
            ))
            .accessibilityLabel("Whole Word")
        }
    }

    private var results: some View {
        List {
            ForEach(search.sections) { section in
                Section(section.relativePath) {
                    ForEach(section.hits) { hit in
                        Button { scene.openWorkspaceSearchHit(hit, in: section) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Line \(hit.line)").font(.caption).foregroundStyle(.secondary)
                                Text(highlightedPreview(hit))
                                    .font(.body).lineLimit(3).multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("\(section.relativePath), line \(hit.line). \(hit.preview)")
                        .accessibilityHint("Opens the match")
                        .accessibilityAddTraits(.isButton)
                    }
                    if section.truncated {
                        Text("More matches in this file were not shown.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
    }

    private func highlightedPreview(_ hit: IOSWorkspaceSearchHit) -> AttributedString {
        guard let range = Range(hit.previewMatchRange, in: hit.preview) else { return AttributedString(hit.preview) }
        var result = AttributedString(hit.preview[..<range.lowerBound])
        var match = AttributedString(hit.preview[range])
        match.inlinePresentationIntent = .stronglyEmphasized
        result += match
        result += AttributedString(hit.preview[range.upperBound...])
        return result
    }
}
