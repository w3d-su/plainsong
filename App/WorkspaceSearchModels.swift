import Foundation
import MarkdownCore
import SwiftUI
import WorkspaceKit

enum WorkspaceSidebarMode: String, CaseIterable, Equatable { case files, search }

struct WorkspaceSearchUIState: Equatable {
    var mode: WorkspaceSidebarMode = .files, queryText = "", matchCase = false, wholeWord = false
    var focusRequestID: UInt64 = 0, focusAppliedID: UInt64 = 0, focusSupersededID: UInt64 = 0
    var pendingResumeGeneration: UInt64?

    func makeTextSearchQuery() -> TextSearchQuery {
        .init(pattern: queryText, caseSensitivity: matchCase ? .sensitive : .smart, wholeWord: wholeWord)
    }
}

struct WorkspaceSearchResultFileSectionID: Hashable {
    let pathUTF8: Data; let queryGeneration: UInt64
    init(pathUTF8: Data, queryGeneration: UInt64) {
        self.pathUTF8 = pathUTF8; self.queryGeneration = queryGeneration
    }

    init(relativePath: String, queryGeneration: UInt64) {
        self.init(pathUTF8: Data(relativePath.utf8), queryGeneration: queryGeneration)
    }
}

struct WorkspaceSearchResultRowID: Hashable {
    let pathUTF8: Data; let queryGeneration: UInt64; let matchLocation, matchLength, ordinal: Int

    init(pathUTF8: Data, queryGeneration: UInt64, match: TextSearchMatch, ordinal: Int) {
        self.pathUTF8 = pathUTF8; self.queryGeneration = queryGeneration
        matchLocation = match.range.location; matchLength = match.range.length; self.ordinal = ordinal
    }

    init(relativePath: String, queryGeneration: UInt64, match: TextSearchMatch, ordinal: Int) {
        self.init(pathUTF8: Data(relativePath.utf8), queryGeneration: queryGeneration, match: match, ordinal: ordinal)
    }
}

enum WorkspaceSearchStatusPresentation: Equatable {
    case hidden, waiting, noResults, prompt(String), validationFailure(String), serviceFailure(String)
    case searching(completedFileCount: Int, candidateFileCount: Int)
}

enum WorkspaceSearchBanner: Equatable, Identifiable {
    case skipped(count: Int, detailLines: [String], omittedDetailCount: Int), globalTruncation
    case perFileTruncation(pathCount: Int)

    var id: String {
        switch self {
        case let .skipped(count, _, omitted): "skipped-\(count)-\(omitted)"
        case .globalTruncation: "global-truncation"
        case let .perFileTruncation(count): "per-file-truncation-\(count)"
        }
    }
}

struct WorkspaceSearchResultRowModel: Equatable, Identifiable {
    let id: WorkspaceSearchResultRowID; let lineNumber: Int; let snippet: String
    let previewMatchRange: NSRange; let canActivate: Bool
}

struct WorkspaceSearchResultFileSectionModel: Equatable, Identifiable {
    let id: WorkspaceSearchResultFileSectionID; let relativePath: String; let matchCount: Int
    let isTruncated, canActivate: Bool; let rows: [WorkspaceSearchResultRowModel]
}

struct WorkspaceSearchResultsPresentation: Equatable {
    var status: WorkspaceSearchStatusPresentation; var sections: [WorkspaceSearchResultFileSectionModel]
    var banners: [WorkspaceSearchBanner]; var showsRetry: Bool
    static let empty = Self(status: .hidden, sections: [], banners: [], showsRetry: false)
}

struct WorkspaceSearchResultsPresentationInputs: Equatable {
    let searchState: WorkspaceSearchState; let queryText: String
    let canUseWorkspaceSearch, isWorkspaceSearchReady: Bool
}

final class WorkspaceSearchResultSectionsCache {
    private var fileResults: [WorkspaceSearchFileResult] = []
    private var cachedSections: [WorkspaceSearchResultFileSectionModel] = []
    private var queryGeneration: UInt64?; private(set) var builtSectionCount = 0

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
        var secs = Array(cachedSections.prefix(reusable))
        secs.reserveCapacity(fileResults.count)
        for item in fileResults[reusable...] {
            secs.append(WorkspaceSearchResultsPresenter.makeSection(for: item, queryGeneration: queryGeneration))
        }
        builtSectionCount += fileResults.count - reusable
        self.fileResults = fileResults; self.queryGeneration = queryGeneration; cachedSections = secs
        return secs
    }
}

enum WorkspaceSearchSnippetHighlight {
    static func attributedSnippet(_ snippet: String, matchRange: NSRange) -> AttributedString {
        let ns = snippet as NSString, len = ns.length
        guard matchRange.location != NSNotFound, matchRange.location >= 0, matchRange.length > 0,
              NSMaxRange(matchRange) <= len else { return AttributedString(snippet) }
        var out = AttributedString()
        if matchRange.location > 0 { out += AttributedString(ns.substring(with: .init(
            location: 0,
            length: matchRange.location
        ))) }
        var hit = AttributedString(ns.substring(with: matchRange))
        hit.backgroundColor = .yellow.opacity(0.35); hit.font = .callout.weight(.semibold); out += hit
        let end = NSMaxRange(matchRange)
        if end < len { out += AttributedString(ns.substring(with: .init(location: end, length: len - end))) }
        return out
    }
}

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
        case .moveDown, .moveUp:
            guard !orderedIDs.isEmpty else { return nil }
            let down = action == .moveDown
            guard let cur = valid,
                  let idx = orderedIDs.firstIndex(of: cur) else { return down ? orderedIDs.first : orderedIDs.last }
            let target = down ? idx + 1 : idx - 1
            return orderedIDs.indices.contains(target) ? orderedIDs[target] : cur
        }
    }

    static func resolvedSelection(
        _ selection: WorkspaceSearchResultRowID?, orderedIDs: [WorkspaceSearchResultRowID], queryGeneration: UInt64
    ) -> WorkspaceSearchResultRowID? {
        selection.flatMap { $0.queryGeneration == queryGeneration && orderedIDs.contains($0) ? $0 : nil }
    }
}

enum WorkspaceSearchAccessibility {
    static var queryField: String {
        WorkspaceSearchFieldFocus.accessibilityIdentifier
    }

    static let modePicker = "plainsong.workspaceSearch.mode", matchCase = "plainsong.workspaceSearch.matchCase"
    static let wholeWord = "plainsong.workspaceSearch.wholeWord", resultsList = "plainsong.workspaceSearch.results"
    static let status = "plainsong.workspaceSearch.status", banners = "plainsong.workspaceSearch.banners"
    static let retry = "plainsong.workspaceSearch.retry"

    static func row(_ rowID: WorkspaceSearchResultRowID) -> String {
        let hex = rowID.pathUTF8.map { String(format: "%02x", $0) }.joined()
        return "plainsong.workspaceSearch.row.\(hex).g\(rowID.queryGeneration).l\(rowID.matchLocation)"
            + ".n\(rowID.matchLength).o\(rowID.ordinal)"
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
        case let .prompt(msg): msg
        case .waiting: "Waiting to search"
        case let .searching(done, total): total > 0 ? "Searching \(done) of \(total)" : "Searching"
        case .noResults: "No Results"
        case let .validationFailure(msg): "Search validation error: \(msg)"
        case let .serviceFailure(msg): "Search error: \(msg)"
        }
    }

    static func bannerLabel(_ banner: WorkspaceSearchBanner) -> String {
        switch banner {
        case let .skipped(count, lines, omitted):
            var text = "Skipped \(count) file\(count == 1 ? "" : "s")"
            if omitted > 0 { text += ", \(omitted) detail\(omitted == 1 ? "" : "s") omitted" }
            if !lines.isEmpty { text += ". " + lines.prefix(3).joined(separator: "; ") }
            return text
        case .globalTruncation: return "Results truncated because the global match limit was reached"
        case let .perFileTruncation(count): return "Results truncated in \(count) file\(count == 1 ? "" : "s")"
        }
    }
}

enum WorkspaceSearchResultsPresenter {
    struct ActivationTarget {
        let context: WorkspaceSearchContext; let fileResult: WorkspaceSearchFileResult; let match: TextSearchMatch
    }

    static func make(
        _ inputs: WorkspaceSearchResultsPresentationInputs, sections: WorkspaceSearchResultSectionsCache? = nil
    ) -> WorkspaceSearchResultsPresentation {
        make(
            searchState: inputs.searchState, queryText: inputs.queryText,
            canUseWorkspaceSearch: inputs.canUseWorkspaceSearch,
            isWorkspaceSearchReady: inputs.isWorkspaceSearchReady, sectionsCache: sections
        )
    }

    static func make(
        searchState: WorkspaceSearchState, queryText: String,
        canUseWorkspaceSearch: Bool, isWorkspaceSearchReady: Bool,
        sectionsCache: WorkspaceSearchResultSectionsCache? = nil
    ) -> WorkspaceSearchResultsPresentation {
        let typePrompt = "Type to search Markdown and MDX files."
        if !canUseWorkspaceSearch || !isWorkspaceSearchReady || queryText.isEmpty {
            let msg = !canUseWorkspaceSearch ? "Open a folder workspace to search."
                : !isWorkspaceSearchReady ? "Preparing workspace…" : typePrompt
            return .init(status: .prompt(msg), sections: [], banners: [], showsRetry: false)
        }
        let gen = searchState.queryGeneration
        let secs = sectionsCache?.sections(for: searchState.fileResults, queryGeneration: gen)
            ?? makeSections(fileResults: searchState.fileResults, queryGeneration: gen)
        let banners = makeBanners(searchState: searchState)
        let out: (WorkspaceSearchStatusPresentation, Bool, Bool, Bool) -> WorkspaceSearchResultsPresentation = {
            .init(status: $0, sections: $1 ? secs : [], banners: $2 ? banners : [], showsRetry: $3)
        }
        switch searchState.phase {
        case .idle: return out(secs.isEmpty ? .prompt(typePrompt) : .hidden, true, true, false)
        case .debouncing: return out(.waiting, true, false, false)
        case .searching:
            let pr = searchState.progress
            return out(
                .searching(
                    completedFileCount: pr?.completedFileCount ?? 0,
                    candidateFileCount: pr?.candidateFileCount ?? 0
                ),
                true, true, false
            )
        case .completed: return out(secs.isEmpty ? .noResults : .hidden, true, true, false)
        case let .validationFailure(err):
            let msg = switch err {
            case .emptyQuery: "Enter a search pattern."
            case .newlineInQuery: "Search pattern cannot contain a newline."
            case let .overlongQuery(maxLen): "Search pattern is too long (max \(maxLen) UTF-16 units)."
            }
            return out(.validationFailure(msg), false, false, false)
        case .serviceFailure(.unexpectedProducerFailure):
            return out(.serviceFailure("Search failed unexpectedly."), true, true, true)
        }
    }

    static func makeSections(
        fileResults: [WorkspaceSearchFileResult], queryGeneration: UInt64
    ) -> [WorkspaceSearchResultFileSectionModel] {
        fileResults.map { makeSection(for: $0, queryGeneration: queryGeneration) }
    }

    static func makeSection(
        for fileResult: WorkspaceSearchFileResult, queryGeneration: UInt64
    ) -> WorkspaceSearchResultFileSectionModel {
        let pathUTF8 = Data(fileResult.relativePath.utf8), canActivate = fileResult.fileAuthority != nil
        let rows = fileResult.matches.enumerated().map { ord, match in
            WorkspaceSearchResultRowModel(
                id: .init(pathUTF8: pathUTF8, queryGeneration: queryGeneration, match: match, ordinal: ord),
                lineNumber: match.line, snippet: match.preview,
                previewMatchRange: match.previewMatchRange, canActivate: canActivate
            )
        }
        return .init(
            id: .init(pathUTF8: pathUTF8, queryGeneration: queryGeneration), relativePath: fileResult.relativePath,
            matchCount: fileResult.matches.count, isTruncated: fileResult.isTruncated, canActivate: canActivate,
            rows: rows
        )
    }

    static func activationLookup(
        rowID: WorkspaceSearchResultRowID, searchState: WorkspaceSearchState
    ) -> ActivationTarget? {
        guard let ctx = searchState.activeContext, ctx.queryGeneration == rowID.queryGeneration,
              searchState.queryGeneration == rowID.queryGeneration,
              let file = searchState.fileResults.first(where: { Data($0.relativePath.utf8) == rowID.pathUTF8 }),
              file.fileAuthority != nil, rowID.ordinal >= 0, rowID.ordinal < file.matches.count else { return nil }
        let match = file.matches[rowID.ordinal]
        guard match.range.location == rowID.matchLocation, match.range.length == rowID.matchLength else { return nil }
        return ActivationTarget(context: ctx, fileResult: file, match: match)
    }

    private static func makeBanners(searchState: WorkspaceSearchState) -> [WorkspaceSearchBanner] {
        var banners: [WorkspaceSearchBanner] = []
        let count = searchState.summary?.skippedFileCount ?? searchState.skippedFiles.count
        let details = searchState.summary?.skippedFiles ?? searchState.skippedFiles
        if count > 0 {
            banners.append(.skipped(
                count: count, detailLines: details.map { "\($0.relativePath) — \(skipReason($0.reason))" },
                omittedDetailCount: searchState.summary?.omittedSkippedFileCount ?? 0
            ))
        }
        if searchState.isGloballyTruncated {
            banners.append(.globalTruncation)
        } else if !searchState.truncatedFilePaths.isEmpty {
            banners.append(.perFileTruncation(pathCount: searchState.truncatedFilePaths.count))
        }
        return banners
    }

    private static func skipReason(_ reason: WorkspaceSearchSkipReason) -> String {
        switch reason {
        case .disappeared: "file disappeared"
        case .unreadable: "unreadable"
        case .invalidUTF8: "invalid UTF-8"
        case let .oversized(bytes): "oversized (\(bytes) bytes)"
        case .emptyPath: "empty path"
        case .absolutePath: "absolute path"
        case .pathTraversal: "path traversal"
        case .symlinkEscape: "symlink escape"
        case .unsupportedPhysicalFileKind: "unsupported file kind"
        }
    }
}

#if DEBUG
    @MainActor
    enum WorkspaceSearchKeyboardSmokeProbe {
        static var selectedRowID: WorkspaceSearchResultRowID?
        static var lastReducerAction: WorkspaceSearchSelectionAction?
        static var requestedFocusAttemptRequestID: UInt64?; static var isResultsFocused = false
        static var isResultsToQueryHandoffPending = false, reducerSequence: UInt64 = 0
        static var handoffCancellationCheckSequence: UInt64 = 0, handoffCancellationSequence: UInt64 = 0
        static var requestedFocusAttemptSequence: UInt64 = 0, epoch: UInt64 = 0

        static func reset() {
            selectedRowID = nil; isResultsFocused = false; reducerSequence = 0; lastReducerAction = nil
            isResultsToQueryHandoffPending = false; handoffCancellationCheckSequence = 0
            handoffCancellationSequence = 0; requestedFocusAttemptSequence = 0
            requestedFocusAttemptRequestID = nil; epoch = 0
        }
    }
#endif
