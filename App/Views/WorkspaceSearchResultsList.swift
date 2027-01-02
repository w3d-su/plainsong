import MarkdownCore
import SwiftUI
import WorkspaceKit

/// File name first, parent folder dimmed after it, as in Xcode's Find navigator.
struct WorkspaceSearchSectionPathLabel: View {
    let relativePath: String

    var body: some View {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: true)
        let fileName = components.last.map(String.init) ?? relativePath
        let folder = components.dropLast().joined(separator: "/")
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Text(fileName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .layoutPriority(1)
            if !folder.isEmpty {
                Text(folder).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
        }
        .textCase(nil)
        .help(relativePath)
    }
}

/// Lazy grouped results list for workspace search (WS3C PR B/C).
///
/// Presentation is pure (`WorkspaceSearchResultsPresentation`); this view only renders,
/// routes keyboard selection through `WorkspaceSearchSelectionNavigation`, and forwards
/// activation through `activateWorkspaceSearchResult` with the retained context, file result,
/// and match — never URL reconstruction.
struct WorkspaceSearchResultsList: View {
    let presentation: WorkspaceSearchResultsPresentation
    let queryGeneration: UInt64
    @Binding var selectedRowID: WorkspaceSearchResultRowID?
    @Binding var isResultsFocused: Bool
    @ObservedObject var keyRouter: WorkspaceSearchKeyRouterController
    var onActivateRow: (WorkspaceSearchResultRowID) -> Bool
    var onRetrySearch: () -> Void
    var onEscapeToQueryField: () -> Void
    var onFocusTraversal: () -> Void
    var onActivationResolved: (Bool) -> Void
    var onKeyboardSelectionHandled: (WorkspaceSearchSelectionAction) -> Void

    var body: some View {
        List(selection: $selectedRowID) {
            statusRows
            if !presentation.banners.isEmpty {
                Section {
                    ForEach(presentation.banners) { bannerView($0) }
                }
                .accessibilityIdentifier(WorkspaceSearchAccessibility.banners)
            }
            resultSections
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier(WorkspaceSearchAccessibility.resultsList)
        .accessibilityLabel("Search results")
        .focusable(presentation.sections.contains { !$0.rows.isEmpty })
        .onKeyPress(.upArrow) { handleFocusedKey(.moveUp) }
        .onKeyPress(.downArrow) { handleFocusedKey(.moveDown) }
        .onKeyPress(.return) { handleFocusedKey(.activate) }
        .onKeyPress(.escape) { handleFocusedKey(.escape) }
        .background(
            WorkspaceSearchResultsKeyRouterReader(
                controller: keyRouter,
                onCommand: handleKeyRouterCommand,
                onFocusTraversal: onFocusTraversal
            )
        )
    }

    private func handleFocusedKey(_ command: WorkspaceSearchResultsKeyCommand) -> KeyPress.Result {
        guard isResultsFocused else { return .ignored }
        handleKeyRouterCommand(command)
        return .handled
    }

    @ViewBuilder
    private var statusRows: some View {
        switch presentation.status {
        case .hidden:
            EmptyView()
        case let .prompt(message):
            statusSection(message)
        case .waiting:
            statusSection("Waiting to search…")
        case let .searching(completed, total):
            statusSection(total > 0 ? "Searching \(completed)/\(total)…" : "Searching…", showsProgress: true)
        case .noResults:
            statusSection("No Results")
        case let .validationFailure(message):
            statusSection(message, isError: true)
        case let .serviceFailure(message):
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier(WorkspaceSearchAccessibility.status)
                        .accessibilityLabel(WorkspaceSearchAccessibility.statusLabel(presentation.status) ?? message)
                    if presentation.showsRetry {
                        Button("Retry") { onRetrySearch() }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier(WorkspaceSearchAccessibility.retry)
                            .accessibilityLabel("Retry search")
                    }
                }
            }
        }
    }

    private func statusSection(_ message: String, showsProgress: Bool = false, isError: Bool = false) -> some View {
        Section {
            HStack(spacing: 8) {
                if showsProgress { ProgressView().controlSize(.small).accessibilityHidden(true) }
                Text(message)
                    .font(.callout)
                    .foregroundStyle(isError ? .red : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(WorkspaceSearchAccessibility.status)
            .accessibilityLabel(WorkspaceSearchAccessibility.statusLabel(presentation.status) ?? message)
        }
    }

    @ViewBuilder
    private func bannerView(_ banner: WorkspaceSearchBanner) -> some View {
        switch banner {
        case let .skipped(count, detailLines, omitted):
            VStack(alignment: .leading, spacing: 4) {
                Text(skippedTitle(count: count, omitted: omitted)).font(.caption).foregroundStyle(.secondary)
                ForEach(Array(detailLines.prefix(8).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                }
                if detailLines.count > 8 {
                    let more = detailLines.count - 8
                    Text("…and \(more) more detail\(more == 1 ? "" : "s")").font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 2)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier(WorkspaceSearchAccessibility.banner(banner))
            .accessibilityLabel(WorkspaceSearchAccessibility.bannerLabel(banner))
        case .globalTruncation:
            Label("Results truncated (global match limit)", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
                .accessibilityIdentifier(WorkspaceSearchAccessibility.banner(banner))
                .accessibilityLabel(WorkspaceSearchAccessibility.bannerLabel(banner))
        case let .perFileTruncation(pathCount):
            Label(
                "Results truncated in \(pathCount) file\(pathCount == 1 ? "" : "s")",
                systemImage: "exclamationmark.triangle"
            )
            .font(.caption)
            .foregroundStyle(.orange)
            .accessibilityIdentifier(WorkspaceSearchAccessibility.banner(banner))
            .accessibilityLabel(WorkspaceSearchAccessibility.bannerLabel(banner))
        }
    }

    private var resultSections: some View {
        ForEach(presentation.sections) { section in
            Section {
                ForEach(section.rows) { resultRow($0, section: section) }
            } header: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text").foregroundStyle(.secondary).accessibilityHidden(true)
                    WorkspaceSearchSectionPathLabel(relativePath: section.relativePath)
                    Spacer(minLength: 4)
                    Text("\(section.matchCount)")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                    if section.isTruncated {
                        Image(systemName: "ellipsis.circle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .accessibilityLabel("Truncated")
                            .help("Matches truncated in this file")
                    }
                    if !section.canActivate {
                        Image(systemName: "nosign")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .accessibilityLabel("Unavailable")
                            .help("This result can’t be opened")
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier(WorkspaceSearchAccessibility.section(section.id))
                .accessibilityLabel(WorkspaceSearchAccessibility.sectionLabel(
                    relativePath: section.relativePath,
                    matchCount: section.matchCount,
                    isTruncated: section.isTruncated,
                    canActivate: section.canActivate
                ))
            }
        }
    }

    private func resultRow(
        _ row: WorkspaceSearchResultRowModel,
        section: WorkspaceSearchResultFileSectionModel
    ) -> some View {
        let isSelected = selectedRowID == row.id
        return Button {
            guard row.canActivate else { return }
            selectedRowID = row.id
            onActivationResolved(onActivateRow(row.id))
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(row.lineNumber)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 28, alignment: .trailing)
                Text(WorkspaceSearchSnippetHighlight.attributedSnippet(row.snippet, matchRange: row.previewMatchRange))
                    .font(.callout)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .opacity(row.canActivate ? 1 : 0.55)
        }
        .buttonStyle(.plain)
        .disabled(!row.canActivate)
        .tag(row.id)
        .help(row.canActivate
            ? "Open \(section.relativePath) at line \(row.lineNumber)"
            : "This result can’t be opened")
        .accessibilityIdentifier(WorkspaceSearchAccessibility.row(row.id))
        .accessibilityLabel(WorkspaceSearchAccessibility.rowLabel(
            relativePath: section.relativePath, lineNumber: row.lineNumber, snippet: row.snippet
        ))
        .accessibilityValue(WorkspaceSearchAccessibility.rowValue(canActivate: row.canActivate))
        .accessibilityAddTraits(rowTraits(isSelected: isSelected, canActivate: row.canActivate))
    }

    private func rowTraits(isSelected: Bool, canActivate: Bool) -> AccessibilityTraits {
        switch (canActivate, isSelected) {
        case (true, true): [.isButton, .isSelected]
        case (true, false): .isButton
        case (false, true): .isSelected
        case (false, false): []
        }
    }

    private func applySelection(_ action: WorkspaceSearchSelectionAction) {
        selectedRowID = WorkspaceSearchSelectionNavigation.reduce(
            selection: selectedRowID,
            action: action,
            orderedIDs: WorkspaceSearchSelectionNavigation.orderedRowIDs(in: presentation),
            queryGeneration: queryGeneration
        )
        #if DEBUG
            onKeyboardSelectionHandled(action)
            WorkspaceSearchKeyboardSmokeProbe.publish(
                selection: selectedRowID, resultsFocused: keyRouter.isFirstResponder
            )
        #endif
    }

    private func handleKeyRouterCommand(_ command: WorkspaceSearchResultsKeyCommand) {
        switch command {
        case .moveUp: applySelection(.moveUp)
        case .moveDown: applySelection(.moveDown)
        case .activate:
            guard let selectedRowID else { return }
            onActivationResolved(onActivateRow(selectedRowID))
        case .escape: onEscapeToQueryField()
        }
    }

    private func skippedTitle(count: Int, omitted: Int) -> String {
        let base = "Skipped \(count) file\(count == 1 ? "" : "s")"
        return omitted > 0 ? "\(base) (\(omitted) detail\(omitted == 1 ? "" : "s") omitted)" : base
    }
}
