import AppKit
import MarkdownCore
import STTextView

/// Keeps a single Replace whose write was not applied from leaving an undo step.
///
/// STTextView registers the undo group for a native insert **after** it has notified the
/// delegate, and the coordinator settles a rejected publication inside that notification by
/// restoring the authoritative source. Without this guard the insert's group is still
/// registered afterwards, so `.refused(.writeNotApplied)` would leave a no-op step that
/// swallows the user's next Undo. The guard observes the executor's own write only: when the
/// text-did-change notification shows the exact pre-write source at the pre-write revision in
/// both the App snapshot and the native view, it disables undo registration until the insert
/// returns. The coordinator can then retain prior history for that exact rollback.
/// A reconciliation to different source still invalidates the native ranges.
@MainActor
final class EditorReplaceRejectedWriteUndo {
    private weak var textView: STTextView?
    private weak var coordinator: MarkdownTextViewCoordinator?
    private let base: EditorDocumentSourceSnapshot
    private let onAppliedChange: () -> Void
    private var observer: NSObjectProtocol?
    private(set) var didSuppressUndoRegistration = false

    init(
        textView: STTextView,
        coordinator: MarkdownTextViewCoordinator,
        preWriteSource: String,
        preWriteRevision: Int,
        onAppliedChange: @escaping () -> Void = {}
    ) {
        self.textView = textView
        self.coordinator = coordinator
        base = EditorDocumentSourceSnapshot(source: preWriteSource, revision: preWriteRevision)
        self.onAppliedChange = onAppliedChange
    }

    /// Runs `write` with the guard armed and always restores undo registration afterwards.
    func guarding(_ write: () -> Void) {
        let previousBase = coordinator?.guardedReplacementBase
        coordinator?.guardedReplacementBase = base
        defer { coordinator?.guardedReplacementBase = previousBase }
        observer = NotificationCenter.default.addObserver(
            forName: STTextView.textDidChangeNotification,
            object: textView,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.textDidChange()
            }
        }
        defer { finish() }
        write()
    }

    private func textDidChange() {
        defer {
            if !didSuppressUndoRegistration,
               let snapshot = coordinator?.currentInstalledSourceSnapshot,
               snapshot.revision > base.revision
            {
                onAppliedChange()
            }
        }
        guard !didSuppressUndoRegistration,
              let textView,
              let coordinator,
              let undoManager = textView.undoManager,
              undoManager.isUndoRegistrationEnabled,
              let snapshot = coordinator.currentInstalledSourceSnapshot,
              snapshot == base,
              ExactSourceText.matches(
                  MarkdownTextView.textStorage(of: textView)?.string ?? textView.text ?? "",
                  base.source
              )
        else {
            return
        }
        undoManager.disableUndoRegistration()
        didSuppressUndoRegistration = true
    }

    private func finish() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        observer = nil
        if didSuppressUndoRegistration {
            textView?.undoManager?.enableUndoRegistration()
        }
    }
}
