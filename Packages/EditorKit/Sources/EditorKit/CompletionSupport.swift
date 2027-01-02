import AppKit
import MarkdownCore
import STTextView

@MainActor
final class EditorCompletionRequest {
    weak var textView: STTextView?
    let selection: NSRange
    private let windowID: ObjectIdentifier?

    init(in textView: STTextView) {
        self.textView = textView
        selection = textView.selectedRange()
        windowID = textView.window.map(ObjectIdentifier.init)
    }

    func matches(_ view: STTextView) -> Bool {
        textView === view && windowID == view.window.map(ObjectIdentifier.init) &&
            Self.canComplete(in: view, selection: selection)
    }

    static func canComplete(in view: STTextView, selection: NSRange? = nil) -> Bool {
        let current = view.selectedRange()
        guard view.isEditable, view.isSelectable, !view.hasMarkedText(),
              current.location != NSNotFound, current.length == 0,
              selection == nil || current == selection else { return false }
        guard let window = view.window else { return true }
        return window.isKeyWindow && window.firstResponder === view
    }
}

@MainActor
final class MarkdownCompletionItem: @preconcurrency STCompletionItem {
    private static let kindTitles: [Completion.Kind: String] = [
        .snippet: "Snippet", .language: "Language", .filePath: "File", .imagePath: "Image",
        .headingAnchor: "Heading", .emoji: "Emoji", .frontmatterKey: "Frontmatter", .component: "Component",
    ]
    let id: String, completion: Completion, request: EditorCompletionRequest
    init(completion: Completion, request: EditorCompletionRequest) {
        id = completion.id
        self.completion = completion
        self.request = request
    }

    var view: NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 2, left: 6, bottom: 2, right: 6)
        let label = CompletionRowLabel(labelWithString: completion.label)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle
        let detail = CompletionRowLabel(labelWithString: Self.kindTitles[completion.kind] ?? "")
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

/// A completion row label that always draws in the normal background style. AppKit draws a
/// selected row's labels white in the key window, and STTextView's own selection is white in
/// the light appearance, so they vanished there while accessibility still read them.
final class CompletionRowLabel: NSTextField {
    override static var cellClass: AnyClass? {
        get { CompletionRowLabelCell.self } set {}
    }
}

final class CompletionRowLabelCell: NSTextFieldCell {
    override var backgroundStyle: NSView.BackgroundStyle {
        get { .normal } set {}
    }
}

@MainActor
enum EditorCompletionSupport {
    static let recentCompletionLimit = 20

    static func continuesCompletion(with character: String, kind: Completion.Kind?) -> Bool {
        if character == ")" { return false }
        // A closing colon would otherwise start an empty emoji query, even before the first
        // lookup has identified its kind.
        if character == ":" { return kind == .filePath || kind == .imagePath || kind == .headingAnchor }
        guard character == ">", let kind else { return true }
        return switch kind {
        case .snippet, .filePath, .imagePath, .headingAnchor: true
        case .component, .emoji, .frontmatterKey, .language: false
        }
    }

    /// `` ` `` is no trigger: after ``` the language list waits for the first info character, so
    /// Enter on a bare ``` closes the fence. Every info character asks again and narrows the list.
    static func shouldTriggerCompletion(
        replacementString: String, emojiShortcodePrefixBeforeChange: @autoclosure () -> String?,
        linePrefixBeforeChange: @autoclosure () -> String?, fileKind: FileKind
    ) -> Bool {
        guard replacementString.utf16.count == 1, let unit = replacementString.utf16.first else { return false }
        switch replacementString {
        case "#", ">", "-", "(", "/": return true
        case ":": return false
        case "<": return fileKind == .mdx
        default:
            if isShortcodeBodyChar(unit), emojiShortcodePrefixBeforeChange()?.isEmpty == false { return true }
            return CompletionEngine.typingExtendsFenceInfo(
                linePrefix: linePrefixBeforeChange(), typed: replacementString
            )
        }
    }

    /// The caret's line up to the caret, or nil when the line starts more than `limit` UTF-16
    /// units back, so the per-keystroke trigger check never walks a long line.
    static func linePrefixBeforeSelection(
        in textView: STTextView, selection proposedSelection: NSRange? = nil, limit: Int = 64,
        requiringFence: Bool = false
    ) -> String? {
        guard let storage = MarkdownTextView.textStorage(of: textView)?.mutableString else { return nil }
        let raw = proposedSelection ?? textView.selectedRange()
        guard raw.location != NSNotFound else { return nil }
        let cursor = min(max(raw.location, 0), storage.length)
        if requiringFence, cursor < 3 { return nil }
        var loc = cursor
        while loc > 0 {
            let prev = storage.character(at: loc - 1)
            if prev == 10 || prev == 13 { break }
            if cursor - loc == limit { return nil }
            loc -= 1
        }
        if loc == 0, cursor > 0, storage.character(at: 0) == 0xFEFF { loc += 1 }
        if requiringFence, !startsWithFenceMarker(storage, from: loc, to: cursor) { return nil }
        return storage.substring(with: NSRange(loc, cursor - loc))
    }

    /// Rule out ordinary text before bridging a substring to Swift.
    private static func startsWithFenceMarker(_ storage: NSString, from start: Int, to end: Int) -> Bool {
        var index = start
        while index <= end - 3 {
            let unit = storage.character(at: index)
            if unit != 32, unit != 9 {
                return (unit == 0x60 || unit == 0x7E) && storage.character(at: index + 1) == unit
                    && storage.character(at: index + 2) == unit
            }
            index += 1
        }
        return false
    }

    static func emojiShortcodePrefixBeforeSelection(
        in textView: STTextView, selection proposedSelection: NSRange? = nil, limit: Int = 64
    ) -> String? {
        guard let storage = MarkdownTextView.textStorage(of: textView)?.mutableString else { return nil }
        let raw = proposedSelection ?? textView.selectedRange()
        guard raw.location != NSNotFound else { return nil }
        let cursor = min(max(raw.location, 0), storage.length)
        var loc = cursor, rem = limit
        while loc > 0, rem > 0 {
            let prev = loc - 1, unit = storage.character(at: prev)
            if unit == 58 { // ':'
                // As in CompletionEngine: never straight after an ASCII letter or digit (URLs, times).
                guard prev == 0 || !isASCIIWordCharacter(storage.character(at: prev - 1)) else { return nil }
                return storage.substring(with: NSRange(prev + 1, cursor - prev - 1))
            }
            guard isShortcodeBodyChar(unit) else { return nil }
            loc = prev
            rem -= 1
        }
        return nil
    }

    static func insert(_ completion: Completion, into textView: STTextView, editingGuard: EditingBehaviorGuard) {
        guard !editingGuard.isApplying else { return }
        let len = MarkdownTextView.textStorage(of: textView)?.length ?? 0
        let rep = completion.replacementRange.clamped(toLength: len)
        editingGuard.isApplying = true
        textView.insertText(completion.insertText, replacementRange: rep)
        editingGuard.isApplying = false
        let newLen = MarkdownTextView.textStorage(of: textView)?.length ?? 0
        textView.textSelection = NSRange(min(rep.location + (completion.insertText as NSString).length, newLen), 0)
    }

    static func recentCompletionIDs(
        selecting completionID: String, existing: [String], limit: Int = recentCompletionLimit
    ) -> [String] {
        var seen = Set<String>()
        return Array(([completionID] + existing).filter { seen.insert($0).inserted }.prefix(max(0, limit)))
    }

    private static func isASCIIWordCharacter(_ unit: unichar) -> Bool {
        (48 ... 57).contains(unit) || (65 ... 90).contains(unit) || (97 ... 122).contains(unit)
    }

    private static func isShortcodeBodyChar(_ unit: unichar) -> Bool {
        isASCIIWordCharacter(unit) || unit == 95 || unit == 43 || unit == 45
    }
}
