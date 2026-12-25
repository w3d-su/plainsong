import AppKit
import Foundation
import MarkdownCore
import STTextView

/// Injected commit decision for one Replace (single or batch).
public struct EditorReplaceAuthorization: Sendable {
    public var allowsCommit: @Sendable () -> Bool

    public init(allowsCommit: @escaping @Sendable () -> Bool) {
        self.allowsCommit = allowsCommit
    }

    public static func allowed() -> Self {
        Self { true }
    }

    public static func refused() -> Self {
        Self { false }
    }
}

/// Plain snapshot a Replace must agree with before touching the editor.
public struct EditorReplaceRequest: Equatable, Sendable {
    public let documentIdentity: EditorDocumentIdentity?
    public let sourceRevision: UInt64
    public let queryGeneration: UInt64
    public let session: EditorFindSession
    public let replacement: String

    public init(
        documentIdentity: EditorDocumentIdentity?,
        sourceRevision: UInt64,
        queryGeneration: UInt64,
        session: EditorFindSession,
        replacement: String
    ) {
        self.documentIdentity = documentIdentity
        self.sourceRevision = sourceRevision
        self.queryGeneration = queryGeneration
        self.session = session
        self.replacement = replacement
    }
}

public enum EditorReplaceRefusal: Equatable, Sendable, Error {
    case staleIdentity, staleRevision, staleQueryGeneration, staleSession
    case noCurrentMatch, markedText, unauthorized, wysiwygRangeNotRevealed
    case invalidPlan(EditorReplacePlanRefusal)
    case writerPreflightFailed, writeNotApplied
}

public enum EditorReplaceOutcome: Equatable, Sendable {
    case navigatedToCurrentMatch(NSRange)
    case replaced(EditorReplaceOneMatchPlan)
    case advancedIdentical(EditorReplaceContinuation)
    case unverifiedWrite
    case refused(EditorReplaceRefusal)
}

@MainActor
public struct EditorReplaceBatchCommand {
    public let request: EditorReplaceRequest
    public let prepared: EditorReplacePreparedBatch
    public let authorization: EditorReplaceAuthorization
    public let controller: EditorFindController
    public let editorStamp: EditorReplaceEditorStamp
    public let installations: Set<EditorDocumentBindingInstallation>
    public let recheck: @MainActor () -> EditorReplaceBatchRefusal?

    public init(
        request: EditorReplaceRequest,
        prepared: EditorReplacePreparedBatch,
        authorization: EditorReplaceAuthorization,
        controller: EditorFindController,
        editorStamp: EditorReplaceEditorStamp,
        installations: Set<EditorDocumentBindingInstallation>,
        recheck: @escaping @MainActor () -> EditorReplaceBatchRefusal?
    ) {
        self.request = request
        self.prepared = prepared
        self.authorization = authorization
        self.controller = controller
        self.editorStamp = editorStamp
        self.installations = installations
        self.recheck = recheck
    }
}

public enum EditorReplaceBatchRefusal: Equatable, Sendable, Error {
    case staleIdentity, staleRevision, staleQueryGeneration, staleSession
    case superseded, markedText, unauthorized
    case invalidPlan(EditorReplacePlanRefusal)
    case writerPreflightFailed, writeNotApplied
}

public enum EditorReplaceBatchOutcome: Equatable, Sendable {
    case noChanges(EditorReplaceBatchPlan)
    case replaced(EditorReplaceBatchPlan)
    case unverifiedWrite
    case refused(EditorReplaceBatchRefusal)
}

public enum EditorReplaceBatchDelivery: Equatable, Sendable {
    case delivered(EditorReplaceBatchOutcome)
    case notDelivered(EditorReplaceDeliveryRefusal)
}

/// Preparation-only selection observation removed by App before commit.
@MainActor
public final class EditorReplaceBatchSelectionObservation {
    private let token: NotificationToken

    init(textView: STTextView, onChange: @escaping @MainActor @Sendable () -> Void) {
        token = NotificationToken(NotificationCenter.default.addObserver(
            forName: STTextView.didChangeSelectionNotification,
            object: textView,
            queue: nil
        ) { _ in
            MainActor.assumeIsolated { onChange() }
        })
    }

    public func stop() {
        token.cancel()
    }
}
