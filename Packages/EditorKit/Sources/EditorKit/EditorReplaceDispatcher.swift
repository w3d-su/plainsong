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
        self.documentIdentity = documentIdentity
        self.sourceRevision = sourceRevision
        self.queryGeneration = queryGeneration
        self.session = session
        self.replacement = replacement
    }
}

/// Why a single Replace did not change the source.
public enum EditorReplaceRefusal: Equatable, Sendable, Error {
    case staleIdentity, staleRevision, staleQueryGeneration, staleSession, noCurrentMatch, markedText
    case unauthorized, wysiwygRangeNotRevealed, invalidPlan(EditorReplacePlanRefusal)
    case writerPreflightFailed, writeNotApplied
}

/// Result of one single Replace. No STTextView type crosses this boundary.
public enum EditorReplaceOutcome: Equatable, Sendable {
    case navigatedToCurrentMatch(NSRange), replaced(EditorReplaceOneMatchPlan)
    case advancedIdentical(EditorReplaceContinuation), unverifiedWrite, refused(EditorReplaceRefusal)
}

public enum EditorReplaceBatchRefusal: Equatable, Sendable, Error {
    case staleIdentity, staleRevision, staleQueryGeneration, staleSession, superseded, markedText
    case unauthorized, invalidPlan(EditorReplacePlanRefusal), writerPreflightFailed, writeNotApplied
}

/// Plain values for PR H's result presentation. No-op batches retain the exact
/// session, selection, ordinal, revision, and undo history.
public enum EditorReplaceBatchOutcome: Equatable, Sendable {
    case noChanges(EditorReplaceBatchPlan), replaced(EditorReplaceBatchPlan)
    case unverifiedWrite, refused(EditorReplaceBatchRefusal)
}

/// Why a Replace command never reached the executor. Nothing was validated, navigated,
/// authorized, or written.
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
    /// App checks owned query/replacement field composition in this exact window.
    public let window: ObjectIdentifier
    let installation: EditorDocumentBindingInstallation, sourceRevision: Int?
    /// App captures the raw pre-write selection for off-main batch caret mapping.
    public let selection: NSRange
}

/// One Replace command App routes to the installed editor of the key window.
@MainActor
public struct EditorReplaceCommand {
    public let request: EditorReplaceRequest, authorization: EditorReplaceAuthorization
    public let controller: EditorFindController, editorStamp: EditorReplaceEditorStamp
    /// Live editor installations App has registered for that session. The editor the
    /// command reaches must be one of them.
    public let installations: Set<EditorDocumentBindingInstallation>
    public init(
        request: EditorReplaceRequest, authorization: EditorReplaceAuthorization, controller: EditorFindController,
        editorStamp: EditorReplaceEditorStamp, installations: Set<EditorDocumentBindingInstallation>
    ) {
        self.request = request
        self.authorization = authorization
        self.controller = controller
        self.editorStamp = editorStamp
        self.installations = installations
    }
}

/// The product Replace All command. Preparation owns source construction; delivery
/// checks the originating editor and the final live App tuple in one main-actor turn.
@MainActor
public struct EditorReplaceBatchCommand {
    public let request: EditorReplaceRequest, prepared: EditorReplacePreparedBatch
    public let authorization: EditorReplaceAuthorization, controller: EditorFindController
    public let editorStamp: EditorReplaceEditorStamp, installations: Set<EditorDocumentBindingInstallation>
    /// App checks its action/lifecycle tuple and all owned field editors for marked
    /// text here. The concrete editor is checked separately, immediately afterwards.
    public let recheck: @MainActor () -> EditorReplaceBatchRefusal?
    public init(
        request: EditorReplaceRequest, prepared: EditorReplacePreparedBatch,
        authorization: EditorReplaceAuthorization, controller: EditorFindController,
        editorStamp: EditorReplaceEditorStamp, installations: Set<EditorDocumentBindingInstallation>,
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
    /// Stamp of the key window's installed editor, for a plan App is about to build.
    public static func captureKeyWindowEditorStamp() -> Result<EditorReplaceEditorStamp, EditorReplaceDeliveryRefusal> {
        guard let window = keyWindow else { return .failure(.noKeyWindow) }
        guard let view = installedEditor(in: window) else { return .failure(.noEditorInKeyWindow) }
        return stamp(of: view, in: window).map(Result.success) ?? .failure(.editorNotInstalled)
    }

    /// Delivery through the key window's responder chain (the editor holds focus).
    public static func send(_ command: EditorReplaceCommand) -> EditorReplaceDelivery {
        deliver(command, viaResponderChain: true)
    }

    /// App's fallback when focus is in find chrome or the owned query field: the command
    /// still reaches only the installed editor of the key window.
    public static func sendToKeyWindowEditor(_ command: EditorReplaceCommand) -> EditorReplaceDelivery {
        deliver(command, viaResponderChain: false)
    }

    /// Command-entry composition check without exporting a concrete editor to App.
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

    /// The key window, read live. Tests designate it through
    /// `EditorSelectionProbe.keyWindowOverrideForTesting`, the same seam every other
    /// EditorKit key-window entry point uses; the window must still report `isKeyWindow`.
    static var keyWindow: NSWindow? {
        // An override that designates no window is final. Falling back would reach the test host's own key window.
        let cand: NSWindow? = if let override = EditorSelectionProbe.keyWindowOverrideForTesting {
            override()
        } else { NSApplication.shared.keyWindow }
        return cand?.isKeyWindow == true ? cand : nil
    }

    /// The editor mounted in `window`, regardless of first responder.
    static func installedEditor(in window: NSWindow) -> STTextView? {
        guard let tv = window.contentView?.firstPlainsongEditorView as? STTextView,
              tv.textDelegate is MarkdownTextViewCoordinator else { return nil }
        return tv
    }

    /// First editor on `window`'s responder chain, starting at its first responder.
    static func responderChainEditor(in window: NSWindow) -> STTextView? {
        guard let first = window.firstResponder else { return nil }
        return sequence(first: first, next: \.nextResponder).lazy.compactMap { $0 as? STTextView }.first {
            $0.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier
                && $0.textDelegate is MarkdownTextViewCoordinator
        }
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
        guard let view = viaResponderChain ? responderChainEditor(in: win) : installedEditor(in: win) else {
            return .failure(viaResponderChain ? .noEditorOnResponderChain : .noEditorInKeyWindow)
        }
        guard let coord = view.textDelegate as? MarkdownTextViewCoordinator,
              let live = stamp(of: view, in: win), installations.contains(live.installation)
        else { return .failure(.editorNotInstalled) }
        return live == expected ? .success((coord, view)) : .failure(.staleEditorStamp)
    }
}

@MainActor
extension NSView {
    /// The editor at or below this view. A plain loop on purpose: `lazy.compactMap(…).first` runs its
    /// closure twice for the subview that matches, so a recursive search doubles its cost at every level.
    var firstPlainsongEditorView: NSView? {
        if accessibilityIdentifier() == EditorAccessibility.textViewIdentifier { return self }
        for view in subviews {
            if let editor = view.firstPlainsongEditorView { return editor }
        }
        return nil
    }
}
