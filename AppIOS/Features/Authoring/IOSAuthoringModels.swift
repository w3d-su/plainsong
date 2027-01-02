import EditorKitIOS
import Foundation
import MarkdownCore

/// Shortcut metadata for lane 10. These values do not install `UIKeyCommand`s.
enum IOSAuthoringCatalog {
    static let installsKeyCommands = false
    static let formattingRefusal = "This format can't be applied here."
    static let readOnlyRefusal = "This document is read-only."
    static let focusRefusal = "Return to the editor, then try again."
    static let compositionRefusal = "Finish the current composition first."
    static let editRefusal = "The document changed. Review the draft and try again."
    static let frontmatterRefusal = "This frontmatter field can't be written back."

    static let actions: [IOSAuthoringAction] = [
        action(.bold, "Bold", .toolbar, "b", .command),
        action(.italic, "Italic", .toolbar, "i", .command),
        action(.link, "Link", .toolbar, "k", .command),
        action(.heading(1), "Heading 1", .toolbarGroup("Heading"), "1", .command),
        action(.heading(2), "Heading 2", .toolbarGroup("Heading"), "2", .command),
        action(.heading(3), "Heading 3", .toolbarGroup("Heading"), "3", .command),
        action(.heading(4), "Heading 4", .toolbarGroup("Heading"), "4", .command),
        action(.heading(5), "Heading 5", .toolbarGroup("Heading"), "5", .command),
        action(.heading(6), "Heading 6", .toolbarGroup("Heading"), "6", .command),
        action(.inlineCode, "Inline Code", .toolbarGroup("Code"), nil, []),
        action(.codeFence, "Code Fence", .toolbarGroup("Code"), "k", [.command, .shift]),
        action(.strikethrough, "Strikethrough", .formatMenu, "x", [.control, .command]),
        action(.paragraph, "Paragraph", .formatMenu, "0", .command),
        action(.quote, "Quote", .formatMenu, "q", [.command, .shift]),
        action(.inlineMath, "Insert Inline Math", .formatMenu, nil, []),
        action(.displayMath, "Insert Display Math", .formatMenu, nil, []),
        action(.checkbox, "Toggle Checkbox", .formatMenu, "l", .command),
        action(.formatTable, "Format Table", .formatMenu, "f", [.option, .command]),
        action(.find, "Find", .find, "f", .command),
        action(.nextMatch, "Find Next", .find, "g", .command),
        action(.previousMatch, "Find Previous", .find, "g", [.shift, .command]),
        action(.useSelectionForFind, "Use Selection for Find", .find, "e", .command),
        action(.singleReplace, "Replace", .find, nil, []),
        action(.replaceAll, "Replace All", .find, nil, []),
    ]

    static func title(for id: IOSAuthoringActionID) -> String {
        if id == .code { return "Inline Code" }
        return actions.first { $0.id == id }?.title ?? "Edit"
    }

    static func keyboardIdentity(_ action: IOSAuthoringAction) -> String? {
        action.keyboardInput.map { "\(action.keyboardModifiers.rawValue):\($0)" }
    }

    private static func action(
        _ id: IOSAuthoringActionID, _ title: String, _ placement: IOSAuthoringActionPlacement,
        _ keyboardInput: String?, _ modifiers: IOSKeyboardModifiers
    ) -> IOSAuthoringAction {
        IOSAuthoringAction(
            id: id, title: title, accessibilityLabel: title, placement: placement,
            keyboardInput: keyboardInput, keyboardModifiers: modifiers
        )
    }
}

struct IOSLinkDraft: Identifiable {
    let id = UUID()
    let snapshot: IOSSourceEditorSnapshot
    let planned: MarkdownEditResult
    var label = ""
    var url = ""
    var collectsLabel: Bool
}

struct IOSFrontmatterModel {
    var acceptedText = ""
    var acceptedDeterminingPrefix = ""
    /// `IOSFrontmatterHead.length` of `acceptedText`.
    var acceptedHeadLength: Int?
    var projectedSnapshot: IOSSourceEditorSnapshot?
    var capture: IOSSourceEditorSnapshot?
    var needsRecapture = false
    var drafts: [String: FrontmatterValue] = [:]
    var acceptedParse = FrontmatterParseResult(block: nil)
}

enum IOSFindQueryClassification: Equatable { case empty, invalid, searchable }
enum IOSFindStatus: Equatable { case empty, invalid, searching, noResults, matches }

struct IOSAuthoringFindContext {
    let bindingID: UUID
    let revision: IOSDocumentRevision
    let source: String

    init(snapshot: IOSSourceEditorSnapshot) {
        bindingID = snapshot.bindingID
        revision = snapshot.revision
        source = snapshot.document.text
    }

    func matches(_ snapshot: IOSSourceEditorSnapshot) -> Bool {
        bindingID == snapshot.bindingID && revision == snapshot.revision &&
            ExactSourceText.matches(source, snapshot.document.text)
    }
}

struct IOSFindModel {
    var isPresented = false
    var queryText = ""
    var caseSensitivity: TextSearchCaseSensitivity = .smart
    var wholeWord = false
    var replacement = ""
    var status: IOSFindStatus = .empty
    var counterText = ""
    var message = ""
    var session: EditorFindSession?
    var context: IOSAuthoringFindContext?
    var queryGeneration: UInt64 = 0
    var pendingSteps = 0
    var hasRevealedCurrentMatch = false
    var editorSelection = NSRange(location: 0, length: 0)
    var hasEditorSelection = false
}

enum IOSFindQuery {
    static let invalidMessage = "Find text can't contain a line break or more than 256 characters."
    static let noResultsMessage = "No results."

    static func classify(_ pattern: String) -> IOSFindQueryClassification {
        if pattern.isEmpty { return .empty }
        if pattern.contains(where: \.isNewline) || pattern.utf16.count > TextSearchEngine.maximumPatternUTF16Length {
            return .invalid
        }
        return .searchable
    }

    static func counter(for session: EditorFindSession) -> String {
        guard session.total > 0 else { return "" }
        return "\(session.currentOrdinal ?? 0) / \(session.isTruncated ? "10,000+" : "\(session.total)")"
    }
}

/// The leading part of a document that alone decides its frontmatter parse: a closed
/// block through the terminator of its closing fence line. While that part is unchanged,
/// an edit to the body cannot change the parse, so the panel does not scan and load the
/// YAML again on every keystroke.
enum IOSFrontmatterHead {
    /// UTF-16 length of the head, or `nil` when `text` has no closed block ending in a
    /// line terminator (absent, unclosed, or a closing fence that is the last line and
    /// could still be extended).
    static func length(of text: String, parse: FrontmatterParseResult) -> Int? {
        guard parse.hasFrontmatter, let body = Frontmatter.bodyStart(in: text),
              !body.needsLineEnding else { return nil }
        return body.utf16Offset
    }

    /// Both texts start with the same `length` UTF-16 units.
    static func isShared(_ length: Int, by old: String, and new: String) -> Bool {
        let lhs = old.utf16.prefix(length)
        return lhs.count == length && lhs.elementsEqual(new.utf16.prefix(length))
    }
}

enum IOSAuthoringLink {
    static func needsSheet(_ planned: MarkdownEditResult) -> Bool {
        let replacement = planned.replacementString
        return replacement == "[]()" || (replacement.hasPrefix("[") && replacement.hasSuffix("]()"))
    }

    static func collectsLabel(_ planned: MarkdownEditResult) -> Bool {
        planned.replacementString == "[]()"
    }

    static func submission(planned: MarkdownEditResult, label: String, url: String) -> MarkdownEditResult? {
        if collectsLabel(planned) {
            if label.isEmpty, url.isEmpty { return planned }
            guard planned.replacementString == "[]()" else { return nil }
            return replaced(planned, replacement: "[\(label)](\(url))")
        }
        if url.isEmpty { return planned }
        let storage = planned.replacementString as NSString
        let caret = planned.newSelection.location - planned.replacementRange.location
        guard planned.newSelection.length == 0, caret >= 0, caret <= storage.length else { return nil }
        return replaced(planned, replacement: storage.substring(to: caret) + url + storage.substring(from: caret))
    }

    private static func replaced(_ planned: MarkdownEditResult, replacement: String) -> MarkdownEditResult? {
        let (end, overflow) = planned.replacementRange.location
            .addingReportingOverflow((replacement as NSString).length)
        guard !overflow, end >= 0 else { return nil }
        return MarkdownEditResult(
            replacementRange: planned.replacementRange, replacementString: replacement,
            newSelection: NSRange(location: end, length: 0)
        )
    }
}

@MainActor
protocol IOSAuthoringFindScheduling: AnyObject {
    func schedule(
        operation: @escaping @Sendable () -> EditorFindSession,
        deliver: @escaping @MainActor (EditorFindSession) -> Void
    )
    func cancel()
}

/// One running synchronous scan and one latest pending scan. Cancellation fences
/// delivery, but the running worker must drain before another scan starts.
@MainActor
final class IOSAuthoringDetachedFindScheduler: IOSAuthoringFindScheduling {
    private struct Work {
        let generation: UInt64
        let operation: @Sendable () -> EditorFindSession
        let deliver: @MainActor (EditorFindSession) -> Void
    }

    private let debounceNanoseconds: UInt64
    private var generation: UInt64 = 0
    private var pending: Work?
    private var worker: Task<EditorFindSession, Never>?
    private var runner: Task<Void, Never>?

    init(debounceNanoseconds: UInt64 = 0) {
        self.debounceNanoseconds = debounceNanoseconds
    }

    func schedule(
        operation: @escaping @Sendable () -> EditorFindSession,
        deliver: @escaping @MainActor (EditorFindSession) -> Void
    ) {
        generation &+= 1
        pending = Work(generation: generation, operation: operation, deliver: deliver)
        worker?.cancel()
        guard runner == nil else { return }
        runner = Task { @MainActor [weak self] in await self?.drain() }
    }

    func cancel() {
        generation &+= 1
        pending = nil
        worker?.cancel()
    }

    private func drain() async {
        while let work = pending {
            pending = nil
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
                if generation != work.generation { continue }
            }
            let scan = Task.detached(priority: .userInitiated, operation: work.operation)
            worker = scan
            let session = await scan.value
            worker = nil
            if generation == work.generation { work.deliver(session) }
        }
        runner = nil
    }
}
