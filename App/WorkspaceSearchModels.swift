import Foundation
import MarkdownCore
import SwiftUI
import WorkspaceKit

// MARK: - Search UI State, Accessibility & Selection

enum WorkspaceSidebarMode: String, CaseIterable, Equatable { case files, search }

struct WorkspaceSearchUIState: Equatable {
    var mode: WorkspaceSidebarMode = .files
    var queryText = ""
    var matchCase = false
    var wholeWord = false
    var focusRequestID: UInt64 = 0
    var focusAppliedID: UInt64 = 0
    var focusSupersededID: UInt64 = 0
    var pendingResumeGeneration: UInt64?

    func makeTextSearchQuery() -> TextSearchQuery {
        TextSearchQuery(pattern: queryText, caseSensitivity: matchCase ? .sensitive : .smart, wholeWord: wholeWord)
    }
}

enum WorkspaceSearchFocusArbitration {
    static func shouldApplyFocus(
        requestID: UInt64, appliedID: UInt64, supersededID: UInt64, isKeyWindow: Bool
    ) -> Bool {
        isKeyWindow && requestID > 0 && requestID > appliedID && requestID > supersededID
    }
}

struct WorkspaceSearchResultFileSectionID: Hashable {
    let pathUTF8: Data
    let queryGeneration: UInt64
    init(pathUTF8: Data, queryGeneration: UInt64) {
        self.pathUTF8 = pathUTF8; self.queryGeneration = queryGeneration
    }

    init(relativePath: String, queryGeneration: UInt64) {
        self.init(pathUTF8: Data(relativePath.utf8), queryGeneration: queryGeneration)
    }
}

struct WorkspaceSearchResultRowID: Hashable {
    let pathUTF8: Data
    let queryGeneration: UInt64
    let matchLocation: Int
    let matchLength: Int
    let ordinal: Int

    init(pathUTF8: Data, queryGeneration: UInt64, match: TextSearchMatch, ordinal: Int) {
        self.pathUTF8 = pathUTF8; self.queryGeneration = queryGeneration
        matchLocation = match.range.location; matchLength = match.range.length; self.ordinal = ordinal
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

struct WorkspaceSearchResultsPresentation: Equatable {
    var status: WorkspaceSearchStatusPresentation
    var sections: [WorkspaceSearchResultFileSectionModel]
    var banners: [WorkspaceSearchBanner]
    var showsRetry: Bool
    static let empty = Self(status: .hidden, sections: [], banners: [], showsRetry: false)
}

struct WorkspaceSearchResultsPresentationInputs: Equatable {
    let searchState: WorkspaceSearchState
    let queryText: String
    let canUseWorkspaceSearch: Bool
    let isWorkspaceSearchReady: Bool
}

final class WorkspaceSearchResultSectionsCache {
    private var fileResults: [WorkspaceSearchFileResult] = []
    private var queryGeneration: UInt64?
    private var cachedSections: [WorkspaceSearchResultFileSectionModel] = []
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
        highlighted.font = .callout.weight(.semibold)
        result += highlighted
        let after = NSMaxRange(matchRange)
        if after < length {
            result += AttributedString(nsSnippet.substring(with: NSRange(location: after, length: length - after)))
        }
        return result
    }
}

enum WorkspaceSearchFocusSurface: Equatable { case queryField, results }
enum WorkspaceSearchSelectionAction: Equatable { case selectFirst, selectLast, moveUp, moveDown, clear }

enum WorkspaceSearchSelectionNavigation {
    static func orderedRowIDs(in presentation: WorkspaceSearchResultsPresentation) -> [WorkspaceSearchResultRowID] {
        presentation.sections.flatMap { $0.rows.map(\.id) }
    }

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

    static func resolvedSelection(
        _ selection: WorkspaceSearchResultRowID?, orderedIDs: [WorkspaceSearchResultRowID], queryGeneration: UInt64
    ) -> WorkspaceSearchResultRowID? {
        guard let selection, selection.queryGeneration == queryGeneration,
              orderedIDs.contains(selection) else { return nil }
        return selection
    }
}

enum WorkspaceSearchAccessibility {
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

    static func rowLabel(relativePath: String, lineNumber: Int, snippet: String) -> String {
        "\(relativePath), line \(lineNumber), \(snippet)"
    }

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
        static var epoch: UInt64 = 0

        static func reset() {
            selectedRowID = nil; isResultsFocused = false; reducerSequence = 0; lastReducerAction = nil
            isResultsToQueryHandoffPending = false; handoffCancellationCheckSequence = 0
            handoffCancellationSequence = 0; requestedFocusAttemptSequence = 0
            requestedFocusAttemptRequestID = nil; epoch = 0
        }

        static func publish(selection: WorkspaceSearchResultRowID?, resultsFocused: Bool) {
            selectedRowID = selection; isResultsFocused = resultsFocused; epoch &+= 1
        }

        static func recordReducer(_ action: WorkspaceSearchSelectionAction) {
            reducerSequence &+= 1; lastReducerAction = action; epoch &+= 1
        }

        static func publishHandoffPending(_ isPending: Bool) {
            isResultsToQueryHandoffPending = isPending; epoch &+= 1
        }

        static func recordHandoffCancellation() {
            handoffCancellationSequence &+= 1; epoch &+= 1
        }

        static func recordHandoffCancellationCheck() {
            handoffCancellationCheckSequence &+= 1; epoch &+= 1
        }

        static func recordRequestedFocusAttempt(requestID: UInt64) {
            requestedFocusAttemptSequence &+= 1; requestedFocusAttemptRequestID = requestID; epoch &+= 1
        }
    }
#endif
