import Combine
import Foundation
import MarkdownCore

struct EditorHighlightConfiguration: Equatable {
    let fileKind: FileKind
    let fontName: String
    let fontSize: CGFloat
    let editorTheme: MarkdownEditorTheme
    let customTheme: CustomThemeDocument?
    let appearanceID: String
    let presentation: MarkdownEditorDevelopmentPresentation
}

@MainActor
final class EditorHighlightScheduler: ObservableObject {
    typealias Debounce = HighlightScheduler.Debounce
    private let scheduler: HighlightScheduler
    private var pendingLocalEdit: (binding: EditorDocumentBindingID, source: String)?
    var configuration: EditorHighlightConfiguration?
    /// The document the view shows now. A binding made before a switch knows only its own.
    var shownBindingID: EditorDocumentBindingID?

    init(debounce: @escaping Debounce = { await MarkdownEditorView.waitForHighlightDebounce() }) {
        scheduler = HighlightScheduler(debounce: debounce)
    }

    func restart(
        revision: Int,
        localEdit: String? = nil,
        bindingID: EditorDocumentBindingID? = nil,
        apply: @escaping @MainActor (Int) async -> Void
    ) {
        guard scheduler.isActive else { return }
        pendingLocalEdit = nil
        if let localEdit, let bindingID {
            pendingLocalEdit = (bindingID, localEdit)
        }
        scheduler.restart { [weak self] _ in
            self?.pendingLocalEdit = nil
            await apply(revision)
        }
    }

    /// Consume at most one SwiftUI observation of the edit still waiting to be highlighted.
    /// Compare two live buffers within their access scopes. Sharing the same bytes proves
    /// an exact match in constant time. A copy or a bridged string can safely restart.
    func consumeLocalEdit(_ source: String, bindingID: EditorDocumentBindingID?) -> Bool {
        defer { pendingLocalEdit = nil }
        guard let pendingLocalEdit, pendingLocalEdit.binding == bindingID else { return false }
        return source.utf8.withContiguousStorageIfAvailable { observed in
            pendingLocalEdit.source.utf8.withContiguousStorageIfAvailable { scheduled in
                observed.count == scheduled.count && observed.baseAddress == scheduled.baseAddress
            } ?? false
        } ?? false
    }

    func activate() {
        pendingLocalEdit = nil
        scheduler.activate()
    }

    func cancel() {
        pendingLocalEdit = nil
        scheduler.cancel()
    }
}
