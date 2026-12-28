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
    public let documentIdentity: EditorDocumentIdentity?, sourceRevision, queryGeneration: UInt64
    public let session: EditorFindSession, replacement: String
    public init(
        documentIdentity: EditorDocumentIdentity?, sourceRevision: UInt64,
        queryGeneration: UInt64, session: EditorFindSession, replacement: String
    ) {
        self.documentIdentity = documentIdentity; self.sourceRevision = sourceRevision
        self.queryGeneration = queryGeneration; self.session = session; self.replacement = replacement
    }
}

public enum EditorReplaceRefusal: Equatable, Sendable, Error {
    case staleIdentity, staleRevision, staleQueryGeneration, staleSession, noCurrentMatch, markedText
    case unauthorized, wysiwygRangeNotRevealed, invalidPlan(EditorReplacePlanRefusal)
    case writerPreflightFailed, writeNotApplied
}

public enum EditorReplaceOutcome: Equatable, Sendable {
    case navigatedToCurrentMatch(NSRange), replaced(EditorReplaceOneMatchPlan)
    case advancedIdentical(EditorReplaceContinuation), unverifiedWrite, refused(EditorReplaceRefusal)
}

public enum EditorReplaceBatchRefusal: Equatable, Sendable, Error {
    case staleIdentity, staleRevision, staleQueryGeneration, staleSession, superseded, markedText
    case unauthorized, invalidPlan(EditorReplacePlanRefusal), writerPreflightFailed, writeNotApplied
}

public enum EditorReplaceBatchOutcome: Equatable, Sendable {
    case noChanges(EditorReplaceBatchPlan), replaced(EditorReplaceBatchPlan)
    case unverifiedWrite, refused(EditorReplaceBatchRefusal)
}

public enum EditorReplaceDeliveryRefusal: Equatable, Sendable, Error {
    case noKeyWindow, noEditorOnResponderChain, noEditorInKeyWindow, editorNotInstalled, staleEditorStamp
}

public enum EditorReplaceDelivery: Equatable, Sendable {
    case delivered(EditorReplaceOutcome), notDelivered(EditorReplaceDeliveryRefusal)
}

public enum EditorReplaceBatchDelivery: Equatable, Sendable {
    case delivered(EditorReplaceBatchOutcome), notDelivered(EditorReplaceDeliveryRefusal)
}

/// Opaque proof of the key-window editor a Replace plan was made against.
public struct EditorReplaceEditorStamp: Equatable, Sendable {
    public let window: ObjectIdentifier
    let installation: EditorDocumentBindingInstallation, sourceRevision: Int?
    public let selection: NSRange
}

@MainActor
public struct EditorReplaceCommand {
    public let request: EditorReplaceRequest, authorization: EditorReplaceAuthorization
    public let controller: EditorFindController, editorStamp: EditorReplaceEditorStamp
    public let installations: Set<EditorDocumentBindingInstallation>
    public init(
        request: EditorReplaceRequest, authorization: EditorReplaceAuthorization, controller: EditorFindController,
        editorStamp: EditorReplaceEditorStamp, installations: Set<EditorDocumentBindingInstallation>
    ) {
        self.request = request; self.authorization = authorization; self.controller = controller
        self.editorStamp = editorStamp; self.installations = installations
    }
}

@MainActor
public struct EditorReplaceBatchCommand {
    public let request: EditorReplaceRequest, prepared: EditorReplacePreparedBatch
    public let authorization: EditorReplaceAuthorization, controller: EditorFindController
    public let editorStamp: EditorReplaceEditorStamp, installations: Set<EditorDocumentBindingInstallation>
    public let recheck: @MainActor () -> EditorReplaceBatchRefusal?
    public init(
        request: EditorReplaceRequest, prepared: EditorReplacePreparedBatch,
        authorization: EditorReplaceAuthorization, controller: EditorFindController,
        editorStamp: EditorReplaceEditorStamp, installations: Set<EditorDocumentBindingInstallation>,
        recheck: @escaping @MainActor () -> EditorReplaceBatchRefusal?
    ) {
        self.request = request; self.prepared = prepared; self.authorization = authorization
        self.controller = controller; self.editorStamp = editorStamp
        self.installations = installations; self.recheck = recheck
    }
}

/// Preparation-only selection observation removed by App before commit.
@MainActor
public final class EditorReplaceBatchSelectionObservation {
    private let token: NotificationToken
    init(textView: STTextView, onChange: @escaping @MainActor @Sendable () -> Void) {
        token = NotificationToken(NotificationCenter.default.addObserver(
            forName: STTextView.didChangeSelectionNotification, object: textView, queue: nil
        ) { _ in MainActor.assumeIsolated { onChange() } })
    }

    public func stop() {
        token.cancel()
    }
}

/// Routes single and batch Replace commands to the installed editor in the key window.
@MainActor
public enum EditorReplaceCommandDispatcher {
    public static func captureKeyWindowEditorStamp() -> Result<EditorReplaceEditorStamp, EditorReplaceDeliveryRefusal> {
        guard let window = keyWindow else { return .failure(.noKeyWindow) }
        guard let view = installedEditor(in: window) else { return .failure(.noEditorInKeyWindow) }
        return stamp(of: view, in: window).map(Result.success) ?? .failure(.editorNotInstalled)
    }

    public static func send(_ command: EditorReplaceCommand) -> EditorReplaceDelivery {
        deliver(command, viaResponderChain: true)
    }

    public static func sendToKeyWindowEditor(_ command: EditorReplaceCommand) -> EditorReplaceDelivery {
        deliver(command, viaResponderChain: false)
    }

    public static func batchEditorHasMarkedText(matching expected: EditorReplaceEditorStamp) -> Bool {
        guard let win = keyWindow, let view = installedEditor(in: win),
              stamp(of: view, in: win) == expected else { return false }
        return view.hasMarkedText()
    }

    public static func sendBatch(_ command: EditorReplaceBatchCommand) -> EditorReplaceBatchDelivery {
        deliverBatch(command, viaResponderChain: true)
    }

    public static func sendBatchToKeyWindowEditor(_ command: EditorReplaceBatchCommand) -> EditorReplaceBatchDelivery {
        deliverBatch(command, viaResponderChain: false)
    }

    public static func observeBatchSelectionChanges(
        _ onChange: @escaping @MainActor @Sendable () -> Void
    ) -> EditorReplaceBatchSelectionObservation? {
        guard let win = keyWindow, let view = installedEditor(in: win),
              stamp(of: view, in: win) != nil else { return nil }
        return EditorReplaceBatchSelectionObservation(textView: view, onChange: onChange)
    }

    static var keyWindow: NSWindow? {
        let cand = EditorSelectionProbe.keyWindowOverrideForTesting?() ?? NSApplication.shared.keyWindow
        return cand?.isKeyWindow == true ? cand : nil
    }

    static func installedEditor(in window: NSWindow) -> STTextView? {
        guard let tv = window.contentView?.firstPlainsongEditorView as? STTextView,
              tv.textDelegate is MarkdownTextViewCoordinator else { return nil }
        return tv
    }

    static func stamp(of textView: STTextView, in window: NSWindow) -> EditorReplaceEditorStamp? {
        guard textView.window === window, let coord = textView.textDelegate as? MarkdownTextViewCoordinator,
              coord.isPreparedDocumentInstalled, let inst = coord.currentDocumentBindingInstallation else { return nil }
        return EditorReplaceEditorStamp(
            window: ObjectIdentifier(window), installation: inst,
            sourceRevision: coord.currentInstalledSourceSnapshot?.revision, selection: textView.selectedRange()
        )
    }

    private static func deliver(_ cmd: EditorReplaceCommand, viaResponderChain: Bool) -> EditorReplaceDelivery {
        switch resolveTarget(cmd.editorStamp, installations: cmd.installations, viaResponderChain: viaResponderChain) {
        case let .failure(err): .notDelivered(err)
        case let .success((coord, view)):
            .delivered(coord.performSingleReplace(
                cmd.request, authorization: cmd.authorization, controller: cmd.controller, in: view
            ))
        }
    }

    private static func deliverBatch(
        _ cmd: EditorReplaceBatchCommand, viaResponderChain: Bool
    ) -> EditorReplaceBatchDelivery {
        switch resolveTarget(cmd.editorStamp, installations: cmd.installations, viaResponderChain: viaResponderChain) {
        case let .failure(err): .notDelivered(err)
        case let .success((coord, view)): .delivered(coord.performBatchReplace(cmd, in: view))
        }
    }

    private static func resolveTarget(
        _ expected: EditorReplaceEditorStamp, installations: Set<EditorDocumentBindingInstallation>,
        viaResponderChain: Bool
    ) -> Result<(MarkdownTextViewCoordinator, STTextView), EditorReplaceDeliveryRefusal> {
        guard let win = keyWindow else { return .failure(.noKeyWindow) }
        let found: STTextView? = if viaResponderChain {
            win.firstResponder.flatMap { first in
                sequence(first: first, next: \.nextResponder).compactMap { $0 as? STTextView }.first {
                    $0.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier
                        && $0.textDelegate is MarkdownTextViewCoordinator
                }
            }
        } else { installedEditor(in: win) }
        guard let view = found else {
            return .failure(viaResponderChain ? .noEditorOnResponderChain : .noEditorInKeyWindow)
        }
        guard let coord = view.textDelegate as? MarkdownTextViewCoordinator,
              let live = stamp(of: view, in: win), installations.contains(live.installation)
        else { return .failure(.editorNotInstalled) }
        return live == expected ? .success((coord, view)) : .failure(.staleEditorStamp)
    }
}
