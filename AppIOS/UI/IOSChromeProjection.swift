import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKitContracts
import SwiftUI
import UIKit
import WorkspaceCore
import WorkspaceKitIOS

/// Which single pane occupies the document area when the shell is in toggle mode.
enum IOSEditorPane: Hashable { case source, preview }

/// How the document area arranges the *same* editor and preview instances.
/// The editor stays mounted. The preview is attached only while it is shown.
enum IOSContentLayout: Equatable {
    /// Compact width, or regular width with a content area narrower than 900 pt.
    /// The payload is the pane currently on top.
    case single(IOSEditorPane)
    /// Regular width with content area >= 900 pt: editor and preview side by side.
    case sideBySide

    var showsPreview: Bool {
        switch self {
        case .sideBySide, .single(.preview): true
        case .single(.source): false
        }
    }
}

/// Pure layout rule (handoff 10): decide from the actual content width of the
/// document area — never the device model — so iPad Split View / Stage Manager
/// and an open sidebar land in the right mode.
enum IOSContentLayoutPolicy {
    static let sideBySideMinimumContentWidth: CGFloat = 900

    static func layout(
        prefersRegularWidth: Bool, contentWidth: CGFloat, preferredPane: IOSEditorPane
    ) -> IOSContentLayout {
        prefersRegularWidth && contentWidth >= sideBySideMinimumContentWidth ? .sideBySide : .single(preferredPane)
    }
}

/// Navigation destinations for the compact-width stack.
enum IOSShellRoute: Hashable { case document }

/// User-facing error surfaced by the shell's `.alert`.
struct IOSShellError: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

/// Sheets the shell can present. Content comes from 08/09 hosted views (or a
/// placeholder while those providers are unavailable). Dismissal is never a commit.
enum IOSShellPresentation: Hashable, Identifiable {
    case frontmatter, findReplace, imagePicker, workspaceSearch
    var id: Self {
        self
    }
}

/// Which 08-hosted panel a sheet should contain.
enum IOSShellAuthoringPanel: Hashable { case frontmatter, findReplace }

/// Context handed to hosted sheet content factories (08/09) at presentation time.
/// The hosted view registers `onDismiss` for cancel semantics; the shell invokes
/// it exactly once per dismissal and never signals a commit on the content's behalf.
@MainActor
final class IOSShellSheetContext {
    let facade: any IOSAppSceneControlling
    let editor: (any IOSSourceEditorControlling)?
    let presentation: IOSShellPresentation
    /// For the image flow: the open Markdown document. The writer persists
    /// assets beside that document. The hosted picker passes this location
    /// to `IOSImageInsertionControlling.captureContext`.
    let destination: IOSFileLocation?
    /// For the image flow: the workspace grant captured at presentation time
    /// (surfaces.currentGrant). Nil disables the insert path inside the sheet.
    let grant: IOSWorkspaceGrant?
    private var dismissHandlers: [() -> Void] = []

    init(
        facade: any IOSAppSceneControlling,
        editor: (any IOSSourceEditorControlling)?,
        presentation: IOSShellPresentation,
        destination: IOSFileLocation? = nil,
        grant: IOSWorkspaceGrant? = nil
    ) {
        self.facade = facade
        self.editor = editor
        self.presentation = presentation
        self.destination = destination
        self.grant = grant
    }

    /// The hosted content registers its cancel/rollback notification here.
    /// Called exactly once when the sheet goes away for any reason.
    func onDismiss(_ handler: @escaping () -> Void) {
        dismissHandlers.append(handler)
    }

    func notifyDismissed() {
        let handlers = dismissHandlers
        dismissHandlers = []
        for handler in handlers {
            handler()
        }
    }
}

/// Provider seams the shell needs but C0 does not freeze into
/// `IOSSceneCapabilities`: feature surfaces (08/09) and the native hosted views
/// whose concrete types belong to 04/07. Production wiring fills these in
/// `AppIOS/Composition` (13); tests fill them with doubles. A nil surface means
/// the capability is genuinely unavailable — the shell disables the UI instead
/// of fabricating it.
@MainActor
struct IOSShellFeatureSurfaces {
    /// 08's descriptors/handlers (`IOSAuthoringActionProviding`).
    var authoring: (any IOSAuthoringActionProviding)?
    /// 09's image insertion flow (`IOSImageInsertionControlling`).
    var imageInsertion: (any IOSImageInsertionControlling)?
    /// Hosted view factories. Each is invoked at most once per capability
    /// instance; the returned view is retained by the scene for its lifetime so
    /// layout mode changes never recreate it. A hidden preview is detached.
    var makeEditorView: ((any IOSSourceEditorBinding) -> UIView?)?
    var makePreviewView: ((any IOSPreviewControlling) -> UIView?)?
    var makeAuthoringPanel: ((IOSShellAuthoringPanel, IOSShellSheetContext) -> AnyView?)?
    var makeImagePicker: ((IOSShellSheetContext) -> AnyView?)?
    /// New-file root and image insertion need the access provider's current
    /// grant; a scene snapshot or derived parent is never an implicit grant.
    var currentGrant: (() -> IOSWorkspaceGrant?)?
    /// Directory-grant read used by workspace search. Nil means search cannot
    /// read files; the sheet explains that instead of scanning arbitrary URLs.
    var readWorkspaceDocument: (@MainActor (IOSFileLocation) async throws -> String)?
    var beginWorkspaceSearchSession: (@MainActor () throws -> IOSWorkspaceSearchSession)?
    /// Conflict "Save a Copy" needs a destination picker + lease owned by
    /// composition; nil hides that button (W14).
    var reviewCloudVersions: ((IOSDocumentIdentity) async throws -> IOSCloudVersionReview)?
    var applyCloudVersion: ((UUID, IOSCloudVersionReview) async throws -> Void)?
    /// The versions sheet is the banner's local state; composition cannot see it close.
    var cloudVersionReviewEnded: (() -> Void)?
    var resolveConflictCopy: (() -> Void)?
    /// Workspace refresh requires the live grant; composition routes it (W15).
    var refreshWorkspace: (() -> Void)?
    /// "Open file/folder" needs a UIDocumentPicker grant that must originate
    /// from user selection; composition owns the picker (W16). Nil hides Open.
    var openWorkspace: (() -> Void)?
    /// Recent rows carry opaque record IDs; the scene's existing access service
    /// alone restores bookmarks. Composition owns the list and picker handoff.
    var showRecentWorkspaces: (() -> Void)?
    /// Unavailable access requires explicit file/folder reselection, preserving
    /// the recorded scope. This callback does not reload or replace source.
    var reselectUnavailableWorkspace: (() -> Void)?
    /// HTML and PDF export. Nil hides the command; the shell does not render
    /// or write the file itself.
    var exportDocument: ((IOSDocumentExportKind) -> Void)?
}

/// User-facing descriptions shared by production operations and shell chrome.
/// Provider enums remain diagnostics, never alert copy.
enum IOSOperationFeedback {
    private static let fallback = "The operation couldn't finish. Try again or choose another file or folder."
    private static let accessLost = "Access is no longer available. Choose the file or folder again."
    private static let fileNotReady = "The file isn't available yet. Check its download and connection, then try again."
    private static let providerRetry = "The file provider couldn't finish the operation. " +
        "Your current text is retained. Try again."

    private static func documentMessage(_ failure: IOSDocumentFailure) -> String {
        switch failure {
        case .unavailable: "The document isn't available. Your current text is retained."
        case .documentChanged: "The document or its access changed. Try the operation again."
        case .sourceChanged: "The text changed during the operation. Your current text is retained."
        case .conflict: "The file changed outside this editor. Save a copy of your text or review the disk version."
        case .saveFailed: "The file couldn't be saved. Your current text is retained. " +
            "Try again when its provider is available."
        case .closeFailed: "The current document is still open. Its provider or an external file change prevented a " +
            "safe close. Try again when the provider is available."
        case .recoveryFailed: "A recovery draft couldn't be saved. Keep this document open and save your text to a " +
            "writable location."
        case .indeterminate: "The last operation couldn't be confirmed. " +
            "Check the selected location before trying again."
        case let .access(reason): message(for: reason)
        }
    }

    private static let workspaceMessages: [IOSWorkspaceFailure: String] = [
        .permissionDenied: accessLost,
        .grantChanged: accessLost,
        .outsideGrant: accessLost,
        .offline: fileNotReady,
        .downloading: fileNotReady,
        .unsupportedType: "Choose a Markdown or MDX document.",
        .notFound: "The file could not be found. Choose it again in Files.",
        .readOnly: "This location is read only. Choose a writable location.",
        .alreadyExists: "A file with that name already exists. Choose another name.",
        .requiresDirectoryGrant: "Choose a folder to allow this operation.",
        .invalidPath: "Choose a valid file or folder in Files.",
        .tooLarge: "This file is too large for this operation.",
        .unavailable: providerRetry,
        .coordinationFailed: providerRetry,
        .indeterminate: "The file operation couldn't be confirmed. Check the selected location before trying again.",
    ]

    static func message(for error: Error) -> String {
        if let failure = error as? IOSWorkspaceFailure { return workspaceMessages[failure] ?? fallback }
        guard let failure = error as? IOSDocumentFailure else { return fallback }
        return documentMessage(failure)
    }
}

/// Display comparison only; grants and provider access still authorize I/O.
/// A refresh request ID alone does not redraw the tree, and editor keystrokes
/// keep the same projection. Byte spellings remain distinct in the browser.
enum IOSShellWorkspaceProjection {
    static func matches(_ lhs: IOSWorkspaceSnapshot?, _ rhs: IOSWorkspaceSnapshot?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            if lhs.workspaceID == rhs.workspaceID, lhs.accessGeneration == rhs.accessGeneration,
               lhs.requestID == rhs.requestID { return true }
            return lhs.workspaceID == rhs.workspaceID && lhs.accessGeneration == rhs.accessGeneration &&
                matches(lhs.entries, rhs.entries)
        default:
            return false
        }
    }

    private static func matches(_ lhs: [IOSWorkspaceEntry], _ rhs: [IOSWorkspaceEntry]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { left, right in
            left.id == right.id && left.kind == right.kind && left.availability == right.availability &&
                left.location.workspaceID == right.location.workspaceID &&
                left.location.accessGeneration == right.location.accessGeneration &&
                left.location.relativePath.utf8.elementsEqual(right.location.relativePath.utf8) &&
                left.location.fileURL.absoluteString.utf8.elementsEqual(right.location.fileURL.absoluteString.utf8) &&
                left.location.resourceID == right.location.resourceID && matches(left.children, right.children)
        }
    }
}

/// Deduplicated, Equatable projection of everything shell chrome needs.
/// Facade/document/editor observations publish at keystroke frequency; chrome
/// only republishes when one of these facts actually changes (the same
/// MenuBarState discipline the macOS shell uses for NSMenu churn).
struct IOSShellChromeSnapshot: Equatable {
    enum Status: Equatable { case noDocument, opening, ready, conflict, unavailable, closed }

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
            applyState(scene.documentState, whenNoDocument: true)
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
        documentTitle = stored.location.relativePath.split(separator: "/").last.map(String.init)
            ?? stored.document.fileURL?.lastPathComponent ?? "Untitled"
        applyState(stored.state, whenNoDocument: false)
    }

    private mutating func applyState(_ state: IOSDocumentState?, whenNoDocument: Bool) {
        switch state {
        case .opening:
            status = .opening
        case .ready:
            status = whenNoDocument ? .noDocument : .ready
        case .saving:
            status = whenNoDocument ? .noDocument : .ready
            isSaving = !whenNoDocument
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
                : IOSOperationFeedback.message(for: reason)
        case .closed:
            status = .closed
        case nil:
            status = .noDocument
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
}

/// Retains the scene's single editor and preview host views. The factories run
/// at most once per capability instance; layout transitions, re-renders and
/// even representable re-creation always reuse the same native view, so
/// selection/scroll/Undo/composition can only change through a real attach.
@MainActor
final class IOSSceneHostedViews {
    private struct Slot {
        var sourceID: ObjectIdentifier?
        var view: UIView?

        mutating func resolve(id: ObjectIdentifier?, make: () -> UIView?) -> UIView? {
            guard let id else {
                sourceID = nil
                view = nil
                return nil
            }
            if sourceID == id, let view { return view }
            let created = make()
            view = created
            sourceID = created == nil ? nil : id
            return created
        }
    }

    private var editorSlot = Slot()
    private var previewSlot = Slot()

    func editorView(
        for binding: (any IOSSourceEditorBinding)?, make: ((any IOSSourceEditorBinding) -> UIView?)?
    ) -> UIView? {
        editorSlot.resolve(id: binding.map(ObjectIdentifier.init)) { binding.flatMap { make?($0) } }
    }

    func previewView(
        for controller: (any IOSPreviewControlling)?, make: ((any IOSPreviewControlling) -> UIView?)?
    ) -> UIView? {
        previewSlot.resolve(id: controller.map(ObjectIdentifier.init)) { controller.flatMap { make?($0) } }
    }
}
