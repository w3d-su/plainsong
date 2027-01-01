import Foundation
import MarkdownCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WorkspaceCore
import WorkspaceKitIOS

struct IOSConflictCopyDraft: Identifiable, Sendable {
    let id: UUID
    let suggestedFilename: String
}

struct IOSConflictCopyPickerRequest: Identifiable, Sendable {
    let id: UUID
    let draftID: UUID
    let filename: String
}

struct IOSConflictCopyNotice: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let message: String
}

enum IOSConflictCopyFailure: Error, Equatable, Sendable {
    case originChanged, sourceChanged, destinationChanged, invalidFilename, alreadyExists, unavailable, cancelled
}

enum IOSConflictCopyOutcome: Equatable, Sendable {
    case saved(filename: String)
    case refused(IOSConflictCopyFailure, copyMayExist: Bool)
    case cancelled
}

enum IOSConflictCopyFilename {
    static func suggested(for url: URL, issuance: UUID) -> String {
        let suffix = url.pathExtension.lowercased()
        let ext = ["md", "markdown", "mdx"].contains(suffix) ? suffix : "md"
        var stem = url.deletingPathExtension().lastPathComponent
        while stem.utf8.count > 120 {
            stem.removeLast()
        }
        return "\(stem.isEmpty ? "Document" : stem) Copy \(issuance.uuidString.prefix(8)).\(ext)"
    }

    static func validate(_ input: String) throws -> String {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 240,
              !name.contains("/"), !name.contains("\\"), !name.contains(":"),
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !name.hasPrefix("."), WorkspaceRelativePath(spelling: name) != nil,
              ["md", "markdown", "mdx"].contains((name as NSString).pathExtension.lowercased())
        else { throw IOSConflictCopyFailure.invalidFilename }
        return name
    }
}

enum IOSConflictCopyFeedback {
    static func failure(_ error: Error) -> IOSConflictCopyFailure {
        if let copyFailure = error as? IOSConflictCopyFailure { return copyFailure }
        if error is CancellationError { return .cancelled }
        if let docFailure = error as? IOSDocumentFailure {
            if docFailure == .sourceChanged { return .sourceChanged }
            if case let .access(access) = docFailure { return failure(access) }
        }
        if let wsFailure = error as? IOSWorkspaceFailure {
            if wsFailure == .alreadyExists { return .alreadyExists }
            if wsFailure == .grantChanged || wsFailure == .permissionDenied { return .destinationChanged }
        }
        return .unavailable
    }

    static func notice(for outcome: IOSConflictCopyOutcome, sourceUnavailable: Bool = false) -> IOSConflictCopyNotice? {
        switch outcome {
        case let .saved(filename):
            let tail = sourceUnavailable
                ? "The original is still unavailable. Your current text is retained. " +
                "Open the saved copy from Files to continue."
                : "The original document still has a conflict. Your text and any existing recovery draft " +
                "are retained. Use Reload only when you want to replace the editor text with the file on disk."
            return IOSConflictCopyNotice(title: "Copy Saved", message: "Saved \(filename). \(tail)")
        case .cancelled:
            return nil
        case let .refused(reason, mayExist):
            let text = switch reason {
            case .invalidFilename: "Use a single Markdown or MDX filename without folders."
            case .alreadyExists: "A file with that name already exists. " +
                "Choose another name; no existing file was replaced."
            case .sourceChanged: "The document changed while saving the copy."
            case .originChanged: "The document or its access changed. Start Save a Copy again."
            case .destinationChanged: "Access to the selected folder changed. Select the folder again."
            case .cancelled: "Saving the copy was cancelled."
            case .unavailable: "The copy could not be confirmed."
            }
            let suffix = mayExist ? " A copy may contain the earlier text; inspect the selected folder." : ""
            return IOSConflictCopyNotice(
                title: "Copy Not Confirmed",
                message: text + suffix + " Your current text and the original document state are retained."
            )
        }
    }
}

struct IOSCloudVersionRequest: Identifiable {
    let id = UUID()
    let documentID: IOSDocumentIdentity
}

struct IOSCloudVersionPicker: View {
    let documentID: IOSDocumentIdentity
    let load: (IOSDocumentIdentity) async throws -> IOSCloudVersionReview
    let apply: (UUID, IOSCloudVersionReview) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var review: IOSCloudVersionReview?
    @State private var selected: IOSCloudVersionChoice?
    @State private var confirming = false
    @State private var applying = false
    @State private var applyTask: Task<Void, Never>?
    @State private var error: String?
    @State private var refresh = UUID()

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    Text(error).foregroundStyle(.red)
                    Button("Read Versions Again") { refresh = UUID() }
                } else if let review {
                    ForEach(Array(review.choices.enumerated()), id: \.element.id) { index, version in
                        Button { selected = version } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(version.isCurrent ? "Current iCloud Version" : "Conflicting Version \(index)")
                                    if let device = version.device { Text(device).font(.caption) }
                                    if let date = version.date { Text(date.formatted()).font(.caption) }
                                }
                                Spacer()
                                if selected?.id == version.id { Image(systemName: "checkmark") }
                            }
                        }
                        .accessibilityAddTraits(selected?.id == version.id ? .isSelected : [])
                    }
                    if let selected { previewSection(selected) }
                } else {
                    ProgressView("Reading versions…")
                }
            }
            .disabled(applying)
            .navigationTitle("iCloud Versions")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(applying) }
            }
            .interactiveDismissDisabled(applying)
            .confirmationDialog("Use this version for the original document?", isPresented: $confirming) {
                Button("Use Selected Version", role: .destructive) { applySelected() }
            } message: {
                Text(
                    "Your current editor text will be kept in Recovered Drafts. " +
                        "The other listed iCloud versions will be marked resolved."
                )
            }
        }
        .onDisappear {
            applyTask?.cancel()
            applyTask = nil
        }
        .task(id: refresh) {
            review = nil
            selected = nil
            error = nil
            do {
                let loaded = try await load(documentID)
                try Task.checkCancellation()
                review = loaded
            } catch {
                if !Task.isCancelled { self.error = IOSOperationFeedback.message(for: error) }
            }
        }
    }

    @ViewBuilder
    private func previewSection(_ choice: IOSCloudVersionChoice) -> some View {
        Section("Preview") {
            Text(choice.source.isEmpty ? "(Empty document)" : String(choice.source.prefix(4000)))
                .font(.body.monospaced())
            if choice.source.prefix(4001).count > 4000 {
                NavigationLink("Read Full Version") {
                    ScrollView {
                        Text(choice.source).font(.body.monospaced()).textSelection(.enabled).padding()
                    }
                    .navigationTitle("Version Contents")
                }
            }
        }
        Button("Keep This Version") { confirming = true }
    }

    private func applySelected() {
        guard let review, let selected, !applying else { return }
        applying = true
        applyTask?.cancel()
        applyTask = Task {
            defer {
                applying = false
                applyTask = nil
            }
            do {
                try await apply(selected.id, review)
                dismiss()
            } catch {
                if !Task.isCancelled { self.error = IOSOperationFeedback.message(for: error) }
            }
        }
    }
}

/// Install once with `.background(IOSConflictCopyPresenter(coordinator: copy))`.
/// The owner supplies the existing scene controller; this view creates no I/O.
struct IOSConflictCopyPresenter: View {
    @ObservedObject var coordinator: IOSConflictCopyCoordinator
    @State private var presentedDraftID: UUID?

    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .sheet(
                item: Binding(
                    get: { coordinator.draft },
                    set: { if $0 == nil, let draft = coordinator.draft { coordinator.cancelDraft(draft.id) } }
                ),
                onDismiss: {
                    if let id = presentedDraftID { coordinator.nameSheetDidDismiss(id) }
                    presentedDraftID = nil
                },
                content: { draft in
                    IOSConflictCopyNameSheet(coordinator: coordinator, draft: draft)
                        .onAppear { presentedDraftID = draft.id }
                }
            )
            .alert(
                coordinator.notice?.title ?? "",
                isPresented: Binding(
                    get: { coordinator.draft == nil && coordinator.notice != nil },
                    set: { if !$0 { coordinator.notice = nil } }
                ),
                presenting: coordinator.notice
            ) { _ in Button("OK", role: .cancel) { coordinator.notice = nil } } message: { Text($0.message) }
    }
}

private struct IOSConflictCopyNameSheet: View {
    @ObservedObject var coordinator: IOSConflictCopyCoordinator
    let draft: IOSConflictCopyDraft
    @State private var filename: String

    init(coordinator: IOSConflictCopyCoordinator, draft: IOSConflictCopyDraft) {
        self.coordinator = coordinator
        self.draft = draft
        _filename = State(initialValue: draft.suggestedFilename)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Copy Filename") {
                    TextField("Markdown or MDX filename", text: $filename)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("plainsong.ios.conflict-copy.filename")
                    Text("A copy keeps the original conflict and recovery draft. Existing files are never replaced.")
                        .font(.footnote)
                }
                Section {
                    Button("Choose Folder and Save Copy") {
                        _ = coordinator.requestFolderPicker(draftID: draft.id, filename: filename)
                    }
                    .accessibilityIdentifier("plainsong.ios.conflict-copy.choose-folder")
                    .keyboardShortcut(.defaultAction)
                    .disabled(
                        filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || coordinator.isSaving
                    )
                    if coordinator.isSaving {
                        ProgressView("Saving Copy…").accessibilityIdentifier("plainsong.ios.conflict-copy.progress")
                    }
                }
            }
            .disabled(coordinator.isSaving)
            .navigationTitle("Save a Copy")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { coordinator.cancelDraft(draft.id) }
                        .disabled(coordinator.isSaving)
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .interactiveDismissDisabled(coordinator.isSaving)
        .sheet(item: Binding(
            get: { coordinator.pickerRequest },
            set: { if $0 == nil, let req = coordinator.pickerRequest { coordinator.pickerPresentationEnded(req.id) } }
        )) { request in
            IOSProductionDocumentPicker(request: IOSProductionPickerRequest(scope: .directory)) { urls in
                if urls.isEmpty {
                    coordinator.cancelPicker(request.id)
                } else {
                    _ = coordinator.completePicker(request, urls: urls)
                }
            }
        }
        .alert(
            coordinator.validationNotice?.title ?? "",
            isPresented: Binding(
                get: { coordinator.validationNotice != nil },
                set: { if !$0 { coordinator.validationNotice = nil } }
            ),
            presenting: coordinator.validationNotice
        ) { _ in Button("OK", role: .cancel) { coordinator.validationNotice = nil } } message: { Text($0.message) }
    }
}
