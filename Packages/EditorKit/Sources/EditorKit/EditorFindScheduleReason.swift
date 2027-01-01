import MarkdownCore

/// Why a match was scheduled — decides whether completion emits navigation and whether the
/// match waits for further typing first.
///
/// Product rules (docs/editor-find-gates.md §5.1):
/// - `.query` / `.options` → navigate to the match resolved from the caret anchor
/// - `.edit` / `.rebind` → recompute session/counter only; do **not** move selection
enum EditorFindScheduleReason: Equatable {
    case query
    /// Match Case or Whole Word changed for the pattern Find already has. No further keys follow
    /// a toggle, so this match does not wait. A reopened bar sends the same query again and does
    /// wait: ⌘F selects the old text, and the next key usually replaces it.
    case options
    /// ⌘E / pattern-only: recompute counter, no auto-navigate.
    case patternOnly
    case edit
    case rebind
    /// One post-write rescan. `resumeUTF16` is the continuation anchor.
    case replacement(resumeUTF16: Int)

    /// ⌘E (`emitsNavigation` is false) recomputes the counter without auto-jumping.
    init(query: TextSearchQuery?, previous: TextSearchQuery?, emitsNavigation: Bool) {
        if !emitsNavigation {
            self = .patternOnly
        } else if let query, query != previous, query.pattern == previous?.pattern {
            self = .options
        } else {
            self = .query
        }
    }

    var waitsForTyping: Bool {
        switch self {
        case .options, .replacement: false
        case .query, .patternOnly, .edit, .rebind: true
        }
    }

    var emitsNavigationOnCompletion: Bool {
        switch self {
        case .query, .options, .replacement: true
        case .patternOnly, .edit, .rebind: false
        }
    }
}
