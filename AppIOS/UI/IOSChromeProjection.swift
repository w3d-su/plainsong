import EditorKitIOS
import Foundation
import MarkdownCore
import PreviewKitContracts
import SwiftUI
import UIKit
import WorkspaceCore
import WorkspaceKitIOS

enum IOSEditorPane: Hashable { case source, preview }

enum IOSContentLayout: Equatable {
    case single(IOSEditorPane)
    case sideBySide

    var showsPreview: Bool {
        switch self {
        case .sideBySide, .single(.preview): true
        case .single(.source): false
        }
    }
}

enum IOSContentLayoutPolicy {
    static let sideBySideMinimumContentWidth: CGFloat = 900

    static func layout(
        prefersRegularWidth: Bool, contentWidth: CGFloat, preferredPane: IOSEditorPane
    ) -> IOSContentLayout {
        prefersRegularWidth && contentWidth >= sideBySideMinimumContentWidth ? .sideBySide : .single(preferredPane)
    }
}

enum IOSShellRoute: Hashable { case document }

struct IOSShellError: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

enum IOSShellPresentation: Hashable, Identifiable {
    case frontmatter, findReplace, imagePicker, workspaceSearch
    var id: Self {
        self
    }
}

enum IOSShellAuthoringPanel: Hashable { case frontmatter, findReplace }

@MainActor
final class IOSShellSheetContext {
    let facade: any IOSAppSceneControlling
    let editor: (any IOSSourceEditorControlling)?
    let presentation: IOSShellPresentation
    let destination: IOSFileLocation?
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

@MainActor
struct IOSShellFeatureSurfaces {
    var authoring: (any IOSAuthoringActionProviding)?
    var imageInsertion: (any IOSImageInsertionControlling)?
    var makeEditorView: ((any IOSSourceEditorBinding) -> UIView?)?
    var makePreviewView: ((any IOSPreviewControlling) -> UIView?)?
    var makeAuthoringPanel: ((IOSShellAuthoringPanel, IOSShellSheetContext) -> AnyView?)?
    var makeImagePicker: ((IOSShellSheetContext) -> AnyView?)?
    var currentGrant: (() -> IOSWorkspaceGrant?)?
    var readWorkspaceDocument: (@MainActor (IOSFileLocation) async throws -> String)?
    var beginWorkspaceSearchSession: (@MainActor () throws -> IOSWorkspaceSearchSession)?
    var reviewCloudVersions: ((IOSDocumentIdentity) async throws -> IOSCloudVersionReview)?
    var applyCloudVersion: ((UUID, IOSCloudVersionReview) async throws -> Void)?
    var cloudVersionReviewEnded: (() -> Void)?
    var resolveConflictCopy: (() -> Void)?
    var refreshWorkspace: (() -> Void)?
    var openWorkspace: (() -> Void)?
    var showRecentWorkspaces: (() -> Void)?
    var reselectUnavailableWorkspace: (() -> Void)?
    var exportDocument: ((IOSDocumentExportKind) -> Void)?
}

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
                left.location.resourceID == right.location.resourceID && matches(left.children, rhs: right.children)
        }
    }

    private static func matches(_ lhs: [IOSWorkspaceEntry], rhs: [IOSWorkspaceEntry]) -> Bool {
        matches(lhs, rhs)
    }
}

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
