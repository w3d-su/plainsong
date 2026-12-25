import AppKit
import STTextView

/// Opaque proof of the key-window editor a Replace plan was made against.
public struct EditorReplaceEditorStamp: Equatable, Sendable {
    public let window: ObjectIdentifier
    let installation: EditorDocumentBindingInstallation
    let sourceRevision: Int?
    public let selection: NSRange
}

@MainActor
public struct EditorReplaceCommand {
    public let request: EditorReplaceRequest
    public let authorization: EditorReplaceAuthorization
    public let controller: EditorFindController
    public let editorStamp: EditorReplaceEditorStamp
    public let installations: Set<EditorDocumentBindingInstallation>

    public init(
        request: EditorReplaceRequest,
        authorization: EditorReplaceAuthorization,
        controller: EditorFindController,
        editorStamp: EditorReplaceEditorStamp,
        installations: Set<EditorDocumentBindingInstallation>
    ) {
        self.request = request
        self.authorization = authorization
        self.controller = controller
        self.editorStamp = editorStamp
        self.installations = installations
    }
}

public enum EditorReplaceDeliveryRefusal: Equatable, Sendable, Error {
    case noKeyWindow, noEditorOnResponderChain, noEditorInKeyWindow
    case editorNotInstalled, staleEditorStamp
}

public enum EditorReplaceDelivery: Equatable, Sendable {
    case delivered(EditorReplaceOutcome)
    case notDelivered(EditorReplaceDeliveryRefusal)
}

/// Routes single and batch Replace commands to the installed editor in the key window.
@MainActor
public enum EditorReplaceCommandDispatcher {
    public static func captureKeyWindowEditorStamp()
        -> Result<EditorReplaceEditorStamp, EditorReplaceDeliveryRefusal>
    {
        guard let window = keyWindow else { return .failure(.noKeyWindow) }
        guard let textView = installedEditor(in: window) else { return .failure(.noEditorInKeyWindow) }
        guard let stamp = stamp(of: textView, in: window) else { return .failure(.editorNotInstalled) }
        return .success(stamp)
    }

    public static func send(_ command: EditorReplaceCommand) -> EditorReplaceDelivery {
        routeSingle(command, viaResponderChain: true)
    }

    public static func sendToKeyWindowEditor(_ command: EditorReplaceCommand) -> EditorReplaceDelivery {
        routeSingle(command, viaResponderChain: false)
    }

    public static func batchEditorHasMarkedText(matching expected: EditorReplaceEditorStamp) -> Bool {
        guard let window = keyWindow, let textView = installedEditor(in: window),
              stamp(of: textView, in: window) == expected
        else { return false }
        return textView.hasMarkedText()
    }

    public static func sendBatch(_ command: EditorReplaceBatchCommand) -> EditorReplaceBatchDelivery {
        routeBatch(command, viaResponderChain: true)
    }

    public static func sendBatchToKeyWindowEditor(_ command: EditorReplaceBatchCommand) -> EditorReplaceBatchDelivery {
        routeBatch(command, viaResponderChain: false)
    }

    public static func observeBatchSelectionChanges(
        _ onChange: @escaping @MainActor @Sendable () -> Void
    ) -> EditorReplaceBatchSelectionObservation? {
        guard let window = keyWindow, let textView = installedEditor(in: window),
              stamp(of: textView, in: window) != nil
        else { return nil }
        return EditorReplaceBatchSelectionObservation(textView: textView, onChange: onChange)
    }

    static var keyWindow: NSWindow? {
        let candidate = EditorSelectionProbe.keyWindowOverrideForTesting?() ?? NSApplication.shared.keyWindow
        guard let window = candidate, window.isKeyWindow else { return nil }
        return window
    }

    static func responderChainEditor(in window: NSWindow) -> STTextView? {
        var responder = window.firstResponder
        while let current = responder {
            if let textView = current as? STTextView, isPlainsongEditor(textView) { return textView }
            responder = current.nextResponder
        }
        return nil
    }

    static func installedEditor(in window: NSWindow) -> STTextView? {
        guard let root = window.contentView else { return nil }
        return editor(under: root)
    }

    static func stamp(of textView: STTextView, in window: NSWindow) -> EditorReplaceEditorStamp? {
        guard textView.window === window,
              let coordinator = textView.textDelegate as? MarkdownTextViewCoordinator,
              coordinator.isPreparedDocumentInstalled,
              let installation = coordinator.currentDocumentBindingInstallation
        else { return nil }
        return EditorReplaceEditorStamp(
            window: ObjectIdentifier(window),
            installation: installation,
            sourceRevision: coordinator.currentInstalledSourceSnapshot?.revision,
            selection: textView.selectedRange()
        )
    }

    private static func routeSingle(
        _ command: EditorReplaceCommand, viaResponderChain: Bool
    ) -> EditorReplaceDelivery {
        switch resolveTarget(
            expectedStamp: command.editorStamp, installations: command.installations,
            viaResponderChain: viaResponderChain
        ) {
        case let .failure(refusal):
            .notDelivered(refusal)
        case let .success((coordinator, textView)):
            .delivered(coordinator.performSingleReplace(
                command.request, authorization: command.authorization, controller: command.controller, in: textView
            ))
        }
    }

    private static func routeBatch(
        _ command: EditorReplaceBatchCommand, viaResponderChain: Bool
    ) -> EditorReplaceBatchDelivery {
        switch resolveTarget(
            expectedStamp: command.editorStamp, installations: command.installations,
            viaResponderChain: viaResponderChain
        ) {
        case let .failure(refusal):
            .notDelivered(refusal)
        case let .success((coordinator, textView)):
            .delivered(coordinator.performBatchReplace(
                command.request, prepared: command.prepared, authorization: command.authorization,
                controller: command.controller, recheck: command.recheck, in: textView
            ))
        }
    }

    private static func resolveTarget(
        expectedStamp: EditorReplaceEditorStamp,
        installations: Set<EditorDocumentBindingInstallation>,
        viaResponderChain: Bool
    ) -> Result<(MarkdownTextViewCoordinator, STTextView), EditorReplaceDeliveryRefusal> {
        guard let window = keyWindow else { return .failure(.noKeyWindow) }
        let target = viaResponderChain ? responderChainEditor(in: window) : installedEditor(in: window)
        guard let textView = target else {
            return .failure(viaResponderChain ? .noEditorOnResponderChain : .noEditorInKeyWindow)
        }
        guard let coordinator = textView.textDelegate as? MarkdownTextViewCoordinator,
              let liveStamp = stamp(of: textView, in: window),
              installations.contains(liveStamp.installation)
        else { return .failure(.editorNotInstalled) }
        guard liveStamp == expectedStamp else { return .failure(.staleEditorStamp) }
        return .success((coordinator, textView))
    }

    private static func editor(under view: NSView) -> STTextView? {
        if let textView = view as? STTextView, isPlainsongEditor(textView) { return textView }
        for subview in view.subviews {
            if let match = editor(under: subview) { return match }
        }
        return nil
    }

    private static func isPlainsongEditor(_ textView: STTextView) -> Bool {
        textView.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier
            && textView.textDelegate is MarkdownTextViewCoordinator
    }
}

@MainActor
extension MarkdownTextViewCoordinator {
    var currentDocumentBindingInstallation: EditorDocumentBindingInstallation? {
        installedDocument.installedBindingID.map {
            EditorDocumentBindingInstallation(bindingID: $0, installationID: documentBindingInstallationID)
        }
    }
}
