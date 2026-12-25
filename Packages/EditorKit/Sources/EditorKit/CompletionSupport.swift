import AppKit
import MarkdownCore
import STTextView

@MainActor
final class MarkdownCompletionItem: @preconcurrency STCompletionItem {
    let id: String
    let completion: Completion

    init(completion: Completion) {
        id = completion.id
        self.completion = completion
    }

    var view: NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)

        let label = NSTextField(labelWithString: completion.label)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle

        let detail = NSTextField(labelWithString: completion.kind.displayName)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail

        row.addArrangedSubview(label)
        row.addArrangedSubview(detail)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        detail.setContentHuggingPriority(.required, for: .horizontal)
        row.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        return row
    }
}

@MainActor
enum EditorCompletionSupport {
    static let recentCompletionLimit = 20

    static func shouldTriggerCompletion(
        replacementString: String,
        emojiShortcodePrefixBeforeChange: @autoclosure () -> String?,
        fileKind: FileKind
    ) -> Bool {
        guard replacementString.utf16.count == 1 else { return false }
        switch replacementString {
        case "#", ">", "-", "`", "(", "/": return true
        case "<": return fileKind == .mdx
        default:
            guard let unit = replacementString.utf16.first, isShortcodeBodyChar(unit),
                  let query = emojiShortcodePrefixBeforeChange()
            else { return false }
            return query.utf16.count >= 1
        }
    }

    /// Scans backward for `:shortcode` starting at line start or after whitespace, stopping at
    /// any character outside `[a-zA-Z0-9_+-]` so URLs (`https://...`), timestamps, and CSS
    /// properties never fire spurious completions on every keystroke.
    static func emojiShortcodePrefixBeforeSelection(
        in textView: STTextView,
        selection proposedSelection: NSRange? = nil,
        limit: Int = 64
    ) -> String? {
        guard let storage = MarkdownTextView.textStorage(of: textView)?.mutableString else { return nil }
        let raw = proposedSelection ?? textView.selectedRange()
        guard raw.location != NSNotFound else { return nil }
        let cursor = min(max(raw.location, 0), storage.length)
        var location = cursor
        var remaining = limit
        while location > 0, remaining > 0 {
            let prevLoc = location - 1
            let unit = storage.character(at: prevLoc)
            if unit == 58 { // ':'
                if prevLoc == 0 || isWhitespaceOrBreak(storage.character(at: prevLoc - 1)) {
                    return storage.substring(with: NSRange(location: prevLoc + 1, length: cursor - prevLoc - 1))
                }
                return nil
            }
            guard isShortcodeBodyChar(unit) else { return nil }
            location = prevLoc
            remaining -= 1
        }
        return nil
    }

    static func insert(_ completion: Completion, into textView: STTextView, editingGuard: EditingBehaviorGuard) {
        guard !editingGuard.isApplying else { return }
        let length = MarkdownTextView.textStorage(of: textView)?.length ?? 0
        let replacementRange = completion.replacementRange.clamped(toLength: length)
        editingGuard.isApplying = true
        textView.insertText(completion.insertText, replacementRange: replacementRange)
        editingGuard.isApplying = false
        let newLength = MarkdownTextView.textStorage(of: textView)?.length ?? 0
        let caret = min(replacementRange.location + (completion.insertText as NSString).length, newLength)
        textView.textSelection = NSRange(location: caret, length: 0)
    }

    static func recentCompletionIDs(
        selecting completionID: String, existing: [String], limit: Int = recentCompletionLimit
    ) -> [String] {
        var updated = [completionID]
        for id in existing where id != completionID {
            updated.append(id)
            if updated.count == limit { break }
        }
        return updated
    }

    private static func isShortcodeBodyChar(_ unit: unichar) -> Bool {
        (unit >= 48 && unit <= 57) // 0-9
            || (unit >= 65 && unit <= 90) // A-Z
            || (unit >= 97 && unit <= 122) // a-z
            || unit == 95 || unit == 43 || unit == 45 // '_', '+', '-'
    }

    private static func isWhitespaceOrBreak(_ unit: unichar) -> Bool {
        unit == 32 || unit == 9 || unit == 10 || unit == 13
    }
}

private extension Completion.Kind {
    var displayName: String {
        switch self {
        case .snippet: "Snippet"
        case .language: "Language"
        case .filePath: "File"
        case .imagePath: "Image"
        case .headingAnchor: "Heading"
        case .emoji: "Emoji"
        case .frontmatterKey: "Frontmatter"
        case .component: "Component"
        }
    }
}
