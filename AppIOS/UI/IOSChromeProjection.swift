import EditorKitIOS
import Foundation
import MarkdownCore
import WorkspaceCore
import WorkspaceKitIOS

/// Navigation destinations for the compact-width stack.
enum IOSShellRoute: Hashable {
    case document
}

/// User-facing error surfaced by the shell's `.alert`.
struct IOSShellError: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// Deduplicated, Equatable projection of everything shell chrome needs.
/// Facade/document/editor observations publish at keystroke frequency; chrome
/// only republishes when one of these facts actually changes (the same
/// MenuBarState discipline the macOS shell uses for NSMenu churn).
struct IOSShellChromeSnapshot: Equatable {
    enum Status: Equatable {
        case noDocument
        case opening
        case ready
        case conflict
        case unavailable
        case closed
    }

    var documentIdentity: IOSDocumentIdentity?
    var documentTitle = "Untitled"
    var documentKind: FileKind?
    var isDirty = false
    var isSaving = false
    var status: Status = .noDocument
    var hasCloudVersionConflict = false
    var statusDetail: String?
    var hasWorkspace = false
    var editorCanWrite = false
    var editorFocused = false
    var editorHasMarkedText = false
    var sceneUnavailableReason: String?
    /// Live counts for the open document. Editor statistics win when the binding
    /// belongs to this document; otherwise the stored snapshot is used.
    var statistics: TextStatistics?

    init(scene: IOSAppSceneSnapshot, editor: IOSSourceEditorSnapshot?) {
        sceneUnavailableReason = scene.unavailableReason
        hasWorkspace = scene.workspace != nil
        editorFocused = editor?.isFocused ?? false
        editorHasMarkedText = editor?.hasMarkedText ?? false

        guard let stored = scene.document else {
            editorCanWrite = false
            statistics = nil
            switch scene.documentState {
            case .opening:
                status = .opening
            case let .conflict(_, recovery):
                status = .conflict
                statusDetail = recovery == nil
                    ? "The file changed outside this editor."
                    : "The file changed outside this editor. A recovery copy of your edits was saved."
            case let .unavailable(_, reason):
                status = .unavailable
                hasCloudVersionConflict = reason == .conflict
                statusDetail = hasCloudVersionConflict
                    ? "iCloud has conflicting versions. Review the versions and choose which one to keep."
                    : IOSShellChromeSnapshot.describe(reason)
            case .closed:
                status = .closed
            case .ready, .saving, nil:
                status = .noDocument
            }
            return
        }
        statistics = stored.document.availableStatistics
        if let editor, editor.revision.documentID == stored.revision.documentID {
            statistics = editor.document.availableStatistics ?? (editor.revision == stored.revision ? statistics : nil)
        }
        documentIdentity = stored.revision.documentID
        documentKind = stored.document.fileKind
        isDirty = stored.document.isDirty
        // Writability is the AND of the document store's state (read-only ACL,
        // conflict, unavailable) and the editor binding's own flag. A
        // conflicted store always wins even if a stale snapshot disagrees.
        editorCanWrite = stored.state.canWrite && (editor?.canWrite ?? true)
        if let name = stored.location.relativePath.split(separator: "/").last {
            documentTitle = String(name)
        } else {
            documentTitle = stored.document.fileURL?.lastPathComponent ?? "Untitled"
        }

        switch stored.state {
        case .opening:
            status = .opening
        case .ready:
            status = .ready
        case .saving:
            status = .ready
            isSaving = true
        case let .conflict(_, recovery):
            status = .conflict
            statusDetail = recovery == nil
                ? "The file changed outside this editor."
                : "The file changed outside this editor. A recovery copy of your edits was saved."
        case let .unavailable(_, reason):
            status = .unavailable
            hasCloudVersionConflict = reason == .conflict
            statusDetail = hasCloudVersionConflict
                ? "iCloud has conflicting versions. Review the versions and choose which one to keep."
                : IOSShellChromeSnapshot.describe(reason)
        case .closed:
            status = .closed
        }
    }

    var hasDocument: Bool {
        switch status {
        case .noDocument, .closed: false
        case .opening, .ready, .conflict, .unavailable: true
        }
    }

    var canSave: Bool {
        status == .ready && isDirty && editorCanWrite
    }

    private static func describe(_ failure: IOSDocumentFailure) -> String {
        IOSOperationFeedback.message(for: failure)
    }
}
