import Combine
import Foundation
import MarkdownCore

/// Revision-fenced debounced highlight scheduler delegating to `MarkdownCore.HighlightScheduler`.
@MainActor
final class EditorHighlightScheduler: ObservableObject {
    typealias Debounce = HighlightScheduler.Debounce
    private let scheduler: HighlightScheduler

    init(debounce: @escaping Debounce = { await MarkdownEditorView.waitForHighlightDebounce() }) {
        scheduler = HighlightScheduler(debounce: debounce)
    }

    func restart(revision: Int, apply: @escaping @MainActor (Int) async -> Void) {
        scheduler.restart { _ in await apply(revision) }
    }

    func activate() { scheduler.activate() }
    func cancel() { scheduler.cancel() }
}

/// Padded highlight viewport window. Kept unpublished so scrolling inside the prepared
/// window never rebuilds SwiftUI or restarts the parser.
@MainActor
final class EditorHighlightViewport: ObservableObject {
    private(set) var visibleRange: NSRange?
    private(set) var requestedRange: NSRange?

    func update(_ range: NSRange) -> Bool {
        guard Self.isValid(range), range.length > 0, range != visibleRange else { return false }
        visibleRange = range
        guard let requestedRange else { return true }
        return range.location < requestedRange.location || NSMaxRange(range) > NSMaxRange(requestedRange)
    }

    func beginRequest(selection: NSRange?) {
        requestedRange = MarkdownEditorView.highlightRequestRange(visibleRange: visibleRange, selection: selection)
    }

    func didComplete(range: NSRange) {
        requestedRange = range
    }

    nonisolated static func padded(_ range: NSRange) -> NSRange {
        guard isValid(range) else { return NSRange(location: 0, length: 0) }
        let padding = max(1024, min(4096, range.length / 2))
        let start = max(0, range.location - padding)
        let end = NSMaxRange(range)
        return NSRange(location: start, length: end + min(padding, Int.max - end) - start)
    }

    private nonisolated static func isValid(_ range: NSRange) -> Bool {
        range.location != NSNotFound && range.location >= 0 && range.length >= 0
            && range.location <= Int.max - range.length
    }
}
