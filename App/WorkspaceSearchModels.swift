import Foundation
import MarkdownCore
import SwiftUI
import WorkspaceKit

// MARK: - Search UI State, Accessibility & Selection

/// Sidebar content mode for the fixed-width workspace shell (WS3C).
enum WorkspaceSidebarMode: String, CaseIterable, Equatable { case files, search }

/// App-owned search chrome state (mode, query, case/word, focus tokens).
///
/// Focus is **not** SwiftUI `FocusState`: the Search query control is an owned AppKit
/// `NSTextField` (`WorkspaceSearchQueryField`). Views route focus via key-window eligibility
/// (`WindowKeyStateTracker` / `NSWindow`) and mark `focusAppliedID` only after that field is
/// the real first responder.
struct WorkspaceSearchUIState: Equatable {
    var mode: WorkspaceSidebarMode = .files
    /// Raw query field text. Empty clears the active workspace search.
    var queryText = ""
    /// When true, force case-sensitive matching; when false, use smart case.
    var matchCase = false
    var wholeWord = false
    /// Monotonic focus *request* token. Each request to open or re-focus Search increments it.
    var focusRequestID: UInt64 = 0
    /// Last focus request successfully applied by a **key** window. Background windows must not
    /// advance this; only a key-window receipt after the owned Search `NSTextField` is first
    /// responder may mark applied.
    var focusAppliedID: UInt64 = 0
    /// Last request explicitly superseded by a newer user traversal. This is App-owned so a
    /// remounted Search sidebar cannot replay the request.
    var focusSupersededID: UInt64 = 0
    /// When non-`nil`, a non-empty UI query was deferred because search was not ready for this
    /// workspace generation. Only that pending install may auto-resume; ordinary reloads do not
    /// re-arm this from a mere non-empty query field. Active-query refresh uses a separate,
    /// root-bound intent.
    var pendingResumeGeneration: UInt64?

    /// Maps UI case/word toggles onto the existing `TextSearchQuery` contract.
    ///
    /// Explicit case-insensitive is supported by MarkdownCore but not exposed in v1 UI.
    func makeTextSearchQuery() -> TextSearchQuery {
        TextSearchQuery(pattern: queryText, caseSensitivity: matchCase ? .sensitive : .smart, wholeWord: wholeWord)
    }
}

/// Pure focus arbitration for the Search field.
///
/// Only the key window may apply a request, and only when `requestID` is newer than the
/// App-owned applied receipt. A background window must not consume tokens.
enum WorkspaceSearchFocusArbitration {
    static func shouldApplyFocus(
        requestID: UInt64, appliedID: UInt64, supersededID: UInt64, isKeyWindow: Bool
    ) -> Bool {
        isKeyWindow && requestID > 0 && requestID > appliedID && requestID > supersededID
    }
}

/// Stable file-group identity: exact relative-path UTF-8 bytes + query generation.
struct WorkspaceSearchResultFileSectionID: Hashable {
    let pathUTF8: Data
    let queryGeneration: UInt64
    init(pathUTF8: Data, queryGeneration: UInt64) {
        self.pathUTF8 = pathUTF8
        self.queryGeneration = queryGeneration
    }

    init(relativePath: String, queryGeneration: UInt64) {
        self.init(pathUTF8: Data(relativePath.utf8), queryGeneration: queryGeneration)
    }
}

/// Stable match-row identity. NFC/NFD paths stay distinct via UTF-8 path bytes.
struct WorkspaceSearchResultRowID: Hashable {
    let pathUTF8: Data
    let queryGeneration: UInt64
    let matchLocation: Int
    let matchLength: Int
    let ordinal: Int

    init(pathUTF8: Data, queryGeneration: UInt64, match: TextSearchMatch, ordinal: Int) {
        self.pathUTF8 = pathUTF8
        self.queryGeneration = queryGeneration
        matchLocation = match.range.location
        matchLength = match.range.length
        self.ordinal = ordinal
    }

    init(relativePath: String, queryGeneration: UInt64, match: TextSearchMatch, ordinal: Int) {
        self.init(pathUTF8: Data(relativePath.utf8), queryGeneration: queryGeneration, match: match, ordinal: ordinal)
    }
}

enum WorkspaceSearchStatusPresentation: Equatable {
    case hidden, waiting, noResults
    case prompt(String), searching(completedFileCount: Int, candidateFileCount: Int)
    case validationFailure(String), serviceFailure(String)
}

enum WorkspaceSearchBanner: Equatable, Identifiable {
    case skipped(count: Int, detailLines: [String], omittedDetailCount: Int)
    case globalTruncation
    case perFileTruncation(pathCount: Int)

    var id: String {
        switch self {
        case let .skipped(count, _, omitted): "skipped-\(count)-\(omitted)"
        case .globalTruncation: "global-truncation"
        case let .perFileTruncation(pathCount): "per-file-truncation-\(pathCount)"
        }
    }
}

struct WorkspaceSearchResultRowModel: Equatable, Identifiable {
    let id: WorkspaceSearchResultRowID
    let lineNumber: Int
    let snippet: String
    let previewMatchRange: NSRange
    /// False when the result lacks retained `fileAuthority` (compatibility / non-activatable).
    let canActivate: Bool
}

struct WorkspaceSearchResultFileSectionModel: Equatable, Identifiable {
    let id: WorkspaceSearchResultFileSectionID
    let relativePath: String
    let matchCount: Int
    let isTruncated: Bool
    let canActivate: Bool
    let rows: [WorkspaceSearchResultRowModel]
}

/// Pure presentation snapshot for the Search sidebar results area.
struct WorkspaceSearchResultsPresentation: Equatable {
    var status: WorkspaceSearchStatusPresentation
    var sections: [WorkspaceSearchResultFileSectionModel]
    var banners: [WorkspaceSearchBanner]
    var showsRetry: Bool
    static let empty = Self(status: .hidden, sections: [], banners: [], showsRetry: false)
}

/// Exact inputs consumed by `WorkspaceSearchResultsPresenter.make`, compared with plain
/// `Equatable` to decide whether the memoized presentation must rebuild.
///
/// Direct comparison is deliberately chosen over a generation/phase/count key: the App event
/// path can replace a same-path `fileResults`/`skippedFiles` element in place, and a future
/// ordinary-edit/FSEvent refresh may re-emit a file with an unchanged match count — a count
/// heuristic would misread either as "no change" and serve stale rows. Unchanged inputs stay
/// cheap because the arrays inside `WorkspaceSearchState` compare by copy-on-write storage
/// identity before any element walk.
struct WorkspaceSearchResultsPresentationInputs: Equatable {
    let searchState: WorkspaceSearchState
    let queryText: String
    let canUseWorkspaceSearch: Bool
    let isWorkspaceSearchReady: Bool
}

/// Result sections for the search sidebar, rebuilt only where the file results changed.
///
/// A section depends only on its file result and the query generation. The streamed search
/// state also carries progress counts that change on every completed file, and rebuilding
/// every row of every file for each of those updates made a large search quadratic. This
/// cache keeps the sections of the unchanged leading file results (a stream appends) and
/// builds the rest; a new generation rebuilds everything. Results are compared with plain
/// `Equatable`, so an in-place rewrite of an earlier file is still picked up. Owned by one
/// sidebar view and used only from its updates.
final class WorkspaceSearchResultSectionsCache {
    private var fileResults: [WorkspaceSearchFileResult] = []
    private var queryGeneration: UInt64?
    private var cachedSections: [WorkspaceSearchResultFileSectionModel] = []
    /// Sections built since creation (tests).
    private(set) var builtSectionCount = 0

    func sections(
        for fileResults: [WorkspaceSearchFileResult], queryGeneration: UInt64
    ) -> [WorkspaceSearchResultFileSectionModel] {
        var reusable = 0
        if self.queryGeneration == queryGeneration {
            let limit = min(self.fileResults.count, fileResults.count)
            while reusable < limit, self.fileResults[reusable] == fileResults[reusable] {
                reusable += 1
            }
            if reusable == fileResults.count, reusable == self.fileResults.count { return cachedSections }
        }
        var sections = Array(cachedSections.prefix(reusable))
        sections.reserveCapacity(fileResults.count)
        for fileResult in fileResults[reusable...] {
            sections.append(WorkspaceSearchResultsPresenter.makeSection(
                for: fileResult,
                queryGeneration: queryGeneration
            ))
        }
        builtSectionCount += fileResults.count - reusable
        self.fileResults = fileResults
        self.queryGeneration = queryGeneration
        cachedSections = sections
        return sections
    }
}

enum WorkspaceSearchSnippetHighlight {
    /// Builds an attributed snippet using UTF-16 `NSRange` boundaries (CJK/emoji/combining-safe).
    ///
    /// Call only from visible row rendering — never precompute for the full result set.
    static func attributedSnippet(_ snippet: String, matchRange: NSRange) -> AttributedString {
        let nsSnippet = snippet as NSString
        let length = nsSnippet.length
        guard matchRange.location != NSNotFound, matchRange.location >= 0, matchRange.length > 0,
              NSMaxRange(matchRange) <= length
        else { return AttributedString(snippet) }
        var result = AttributedString()
        if matchRange.location > 0 {
            result += AttributedString(nsSnippet.substring(with: NSRange(location: 0, length: matchRange.location)))
        }
        var highlighted = AttributedString(nsSnippet.substring(with: matchRange))
        highlighted.backgroundColor = .yellow.opacity(0.35)
        // Match the row's `.callout` so the highlight does not jump to body size.
        highlighted.font = .callout.weight(.semibold)
        result += highlighted
        let after = NSMaxRange(matchRange)
        if after < length {
            result += AttributedString(nsSnippet.substring(with: NSRange(location: after, length: length - after)))
        }
        return result
    }
}

/// Navigation actions for the results list. Movement does not wrap.
enum WorkspaceSearchSelectionAction: Equatable { case selectFirst, selectLast, moveUp, moveDown, clear }

/// Pure selection reducer for ordered search-result rows.
///
/// Order is the presentation order already established by the App event path
/// (path-ordered sections, then source-range order within each file). Navigation never cycles.
enum WorkspaceSearchSelectionNavigation {
    /// Flattens section rows into a single ordered identity list.
    static func orderedRowIDs(in presentation: WorkspaceSearchResultsPresentation) -> [WorkspaceSearchResultRowID] {
        presentation.sections.flatMap { $0.rows.map(\.id) }
    }

    /// Returns the next selection for `action`. Stale IDs (missing from `orderedIDs` or
    /// mismatched `queryGeneration`) are treated as no selection before applying the action.
    static func reduce(
        selection: WorkspaceSearchResultRowID?, action: WorkspaceSearchSelectionAction,
        orderedIDs: [WorkspaceSearchResultRowID], queryGeneration: UInt64
    ) -> WorkspaceSearchResultRowID? {
        let valid = resolvedSelection(selection, orderedIDs: orderedIDs, queryGeneration: queryGeneration)
        switch action {
        case .clear: return nil
        case .selectFirst: return orderedIDs.first
        case .selectLast: return orderedIDs.last
        case .moveDown:
            guard !orderedIDs.isEmpty else { return nil }
            guard let cur = valid, let idx = orderedIDs.firstIndex(of: cur) else { return orderedIDs.first }
            let next = orderedIDs.index(after: idx)
            return next < orderedIDs.endIndex ? orderedIDs[next] : cur
        case .moveUp:
            guard !orderedIDs.isEmpty else { return nil }
            guard let cur = valid, let idx = orderedIDs.firstIndex(of: cur) else { return orderedIDs.last }
            return idx == orderedIDs.startIndex ? cur : orderedIDs[orderedIDs.index(before: idx)]
        }
    }

    /// Keeps `selection` only when it is present for the current generation.
    static func resolvedSelection(
        _ selection: WorkspaceSearchResultRowID?, orderedIDs: [WorkspaceSearchResultRowID], queryGeneration: UInt64
    ) -> WorkspaceSearchResultRowID? {
        guard let selection, selection.queryGeneration == queryGeneration,
              orderedIDs.contains(selection) else { return nil }
        return selection
    }
}

/// Accessibility identifiers and label builders for workspace search chrome.
///
/// Identifiers are ASCII and path-byte based so NFC/NFD relatives stay distinct.
enum WorkspaceSearchAccessibility {
    /// Shared with `WorkspaceSearchFieldFocus.accessibilityIdentifier` (single source of truth).
    static var queryField: String {
        WorkspaceSearchFieldFocus.accessibilityIdentifier
    }

    static let modePicker = "plainsong.workspaceSearch.mode"
    static let matchCase = "plainsong.workspaceSearch.matchCase"
    static let wholeWord = "plainsong.workspaceSearch.wholeWord"
    static let resultsList = "plainsong.workspaceSearch.results"
    static let status = "plainsong.workspaceSearch.status"
    static let banners = "plainsong.workspaceSearch.banners"
    static let retry = "plainsong.workspaceSearch.retry"

    static func banner(_ banner: WorkspaceSearchBanner) -> String {
        "plainsong.workspaceSearch.banner.\(banner.id)"
    }

    static func section(_ sectionID: WorkspaceSearchResultFileSectionID) -> String {
        "plainsong.workspaceSearch.section.\(pathToken(sectionID.pathUTF8)).g\(sectionID.queryGeneration)"
    }

    static func row(_ rowID: WorkspaceSearchResultRowID) -> String {
        let token = pathToken(rowID.pathUTF8)
        let loc = "g\(rowID.queryGeneration).l\(rowID.matchLocation).n\(rowID.matchLength).o\(rowID.ordinal)"
        return "plainsong.workspaceSearch.row.\(token).\(loc)"
    }

    /// VoiceOver label: relative path, line number, and snippet (required contract).
    static func rowLabel(relativePath: String, lineNumber: Int, snippet: String) -> String {
        "\(relativePath), line \(lineNumber), \(snippet)"
    }

    /// Extra spoken value for availability (selected is exposed via traits separately).
    static func rowValue(canActivate: Bool) -> String {
        canActivate ? "Available" : "Unavailable"
    }

    static func statusLabel(_ status: WorkspaceSearchStatusPresentation) -> String? {
        switch status {
        case .hidden: nil
        case let .prompt(message): message
        case .waiting: "Waiting to search"
        case let .searching(completed, total): total > 0 ? "Searching \(completed) of \(total)" : "Searching"
        case .noResults: "No Results"
        case let .validationFailure(message): "Search validation error: \(message)"
        case let .serviceFailure(message): "Search error: \(message)"
        }
    }

    static func bannerLabel(_ banner: WorkspaceSearchBanner) -> String {
        switch banner {
        case let .skipped(count, detailLines, omitted):
            var text = "Skipped \(count) file\(count == 1 ? "" : "s")"
            if omitted > 0 { text += ", \(omitted) detail\(omitted == 1 ? "" : "s") omitted" }
            if !detailLines.isEmpty { text += ". " + detailLines.prefix(3).joined(separator: "; ") }
            return text
        case .globalTruncation: return "Results truncated because the global match limit was reached"
        case let .perFileTruncation(count): return "Results truncated in \(count) file\(count == 1 ? "" : "s")"
        }
    }

    static func sectionLabel(relativePath: String, matchCount: Int, isTruncated: Bool, canActivate: Bool) -> String {
        var parts = [relativePath, "\(matchCount) match\(matchCount == 1 ? "" : "es")"]
        if isTruncated { parts.append("truncated") }
        if !canActivate { parts.append("unavailable") }
        return parts.joined(separator: ", ")
    }

    private static func pathToken(_ pathUTF8: Data) -> String {
        pathUTF8.map { String(format: "%02x", $0) }.joined()
    }
}

#if DEBUG
    /// Debug-only observability for the hosted real-event keyboard smoke.
    ///
    /// The smoke drives **real `NSEvent`s** (`window.sendEvent`) through the field editor,
    /// the SwiftUI results focus surface, and the backing table rows; this probe only lets
    /// XCTest observe view-local selection/focus state — it never injects commands.
    @MainActor
    enum WorkspaceSearchKeyboardSmokeProbe {
        static var selectedRowID: WorkspaceSearchResultRowID?
        static var isResultsFocused = false
        static var reducerSequence: UInt64 = 0
        static var lastReducerAction: WorkspaceSearchSelectionAction?
        static var isResultsToQueryHandoffPending = false
        static var handoffCancellationCheckSequence: UInt64 = 0
        static var handoffCancellationSequence: UInt64 = 0
        static var requestedFocusAttemptSequence: UInt64 = 0
        static var requestedFocusAttemptRequestID: UInt64?
        /// Bumped whenever selection or results-focus claims change (for `waitUntil`).
        static var epoch: UInt64 = 0

        static func reset() {
            selectedRowID = nil
            isResultsFocused = false
            reducerSequence = 0
            lastReducerAction = nil
            isResultsToQueryHandoffPending = false
            handoffCancellationCheckSequence = 0
            handoffCancellationSequence = 0
            requestedFocusAttemptSequence = 0
            requestedFocusAttemptRequestID = nil
            epoch = 0
        }

        static func publish(selection: WorkspaceSearchResultRowID?, resultsFocused: Bool) {
            selectedRowID = selection
            isResultsFocused = resultsFocused
            epoch &+= 1
        }

        static func recordReducer(_ action: WorkspaceSearchSelectionAction) {
            reducerSequence &+= 1
            lastReducerAction = action
            epoch &+= 1
        }

        static func publishHandoffPending(_ isPending: Bool) {
            isResultsToQueryHandoffPending = isPending
            epoch &+= 1
        }

        static func recordHandoffCancellation() {
            handoffCancellationSequence &+= 1
            epoch &+= 1
        }

        static func recordHandoffCancellationCheck() {
            handoffCancellationCheckSequence &+= 1
            epoch &+= 1
        }

        static func recordRequestedFocusAttempt(requestID: UInt64) {
            requestedFocusAttemptSequence &+= 1
            requestedFocusAttemptRequestID = requestID
            epoch &+= 1
        }
    }
#endif
