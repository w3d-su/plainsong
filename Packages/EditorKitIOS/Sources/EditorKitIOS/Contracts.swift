import Foundation
import MarkdownCore

public struct IOSSourceEditorSnapshot: Sendable {
    public let bindingID: UUID, revision: IOSDocumentRevision, document: DocumentSnapshot
    public let selection, visibleRange: NSRange
    public let selectionGeneration, accessGeneration: UInt64
    public let hasMarkedText, canWrite, isFocused: Bool
    public init(
        bindingID: UUID, revision: IOSDocumentRevision, document: DocumentSnapshot, selection: NSRange,
        visibleRange: NSRange, selectionGeneration: UInt64, accessGeneration: UInt64,
        hasMarkedText: Bool, canWrite: Bool, isFocused: Bool
    ) {
        self.bindingID = bindingID
        self.revision = revision
        self.document = document
        self.selection = selection
        self.visibleRange = visibleRange
        self.selectionGeneration = selectionGeneration
        self.accessGeneration = accessGeneration
        self.hasMarkedText = hasMarkedText
        self.canWrite = canWrite
        self.isFocused = isFocused
    }
}

public struct IOSAuthorizedEdit: Sendable {
    public let bindingID: UUID, baseRevision: IOSDocumentRevision
    public let selectionGeneration, accessGeneration: UInt64
    public let result: MarkdownEditResult, undoActionName: String
    public init(
        bindingID: UUID, baseRevision: IOSDocumentRevision, selectionGeneration: UInt64,
        accessGeneration: UInt64, result: MarkdownEditResult, undoActionName: String
    ) {
        self.bindingID = bindingID
        self.baseRevision = baseRevision
        self.selectionGeneration = selectionGeneration
        self.accessGeneration = accessGeneration
        self.result = result
        self.undoActionName = undoActionName
    }
}

public enum IOSEditOutcome: Equatable, Sendable {
    case applied(IOSDocumentRevision), refused(IOSEditRefusal)
}

public enum IOSEditRefusal: Error, Equatable, Sendable {
    case bindingChanged, documentChanged, sourceChanged, selectionChanged, accessChanged
    case markedText, readOnly, invalidRange, busy, notFocused, unavailable
}

@MainActor
public protocol IOSSourceEditorControlling: AnyObject {
    func captureSnapshot() -> IOSSourceEditorSnapshot?
    func apply(_ edit: IOSAuthorizedEdit) -> IOSEditOutcome
    func reveal(_ range: NSRange, expected: IOSDocumentRevision) -> Bool
    func undo()
    func redo()
}

/// Binds the exact stored session; only the native editor publishes source writes.
@MainActor
public struct IOSSourceEditorDocumentBinding {
    public let bindingID: UUID, identity: IOSDocumentIdentity, session: DocumentSession
    public let accessGeneration: UInt64, canWrite: Bool
    public init(
        bindingID: UUID, identity: IOSDocumentIdentity, session: DocumentSession,
        accessGeneration: UInt64, canWrite: Bool
    ) {
        self.bindingID = bindingID
        self.identity = identity
        self.session = session
        self.accessGeneration = accessGeneration
        self.canWrite = canWrite
    }
}

public enum IOSSourceEditorEvent: Sendable {
    case snapshotChanged(IOSSourceEditorSnapshot), detached(documentID: IOSDocumentIdentity, bindingID: UUID)
}

@MainActor
public protocol IOSSourceEditorBinding: IOSSourceEditorControlling {
    /// Attaching or replacing a binding fences all work from the old installation.
    func attach(_ binding: IOSSourceEditorDocumentBinding)
    func detach(expected identity: IOSDocumentIdentity, bindingID: UUID)
    func updateAccess(for identity: IOSDocumentIdentity, bindingID: UUID, generation: UInt64, canWrite: Bool)
    /// Changes command ownership only for the expected installed binding.
    func updateCommandFocus(for identity: IOSDocumentIdentity, bindingID: UUID, isFocused: Bool)
    /// No user edit/Undo; marked text or a busy native writer returns deferred.
    func installExternalReload(_ proposal: IOSDocumentReloadProposal) -> IOSDocumentReloadOutcome
    /// Immutable events on main. Subscriber owns/cancels the observation token.
    func observe(_ handler: @escaping @MainActor (IOSSourceEditorEvent) -> Void) -> any IOSObservation
}

@MainActor
final class IOSSourceEditorObservation: IOSObservation {
    typealias Handler = @MainActor (IOSSourceEditorEvent) -> Void
    var handler: Handler?
    private var onCancel: (@MainActor (IOSSourceEditorObservation) -> Void)?
    init(handler: @escaping Handler, onCancel: @escaping @MainActor (IOSSourceEditorObservation) -> Void) {
        self.handler = handler
        self.onCancel = onCancel
    }

    func cancel() {
        handler = nil
        let cleanup = onCancel
        onCancel = nil
        cleanup?(self)
    }
}
