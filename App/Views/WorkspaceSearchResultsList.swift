import AppKit
import Combine
import EditorKit
import MarkdownCore
import SwiftUI
import WorkspaceKit

@MainActor enum WorkspaceSearchFieldFocus {
    static let accessibilityLabel = "Search in workspace", placeholder = "Search in workspace"
    nonisolated static let accessibilityIdentifier = "plainsong.workspaceSearch.queryField"

    static func matchesSearchField(_ textField: NSTextField) -> Bool {
        textField.accessibilityIdentifier() == accessibilityIdentifier
    }

    static func findSearchTextField(in root: NSView?) -> NSTextField? {
        root?.firstSubview { ($0 as? NSTextField).map(matchesSearchField) == true } as? NSTextField
    }

    static func isSearchFieldFirstResponder(in window: NSWindow, expectedField: NSTextField? = nil) -> Bool {
        guard let field = expectedField ?? findSearchTextField(in: window.contentView),
              matchesSearchField(field), let first = window.firstResponder else { return false }
        if let tf = first as? NSTextField { return tf === field }
        return (first as? NSTextView).map { $0.isFieldEditor && field.currentEditor() === $0 } ?? false
    }
}

struct WorkspaceSearchQueryField: NSViewRepresentable {
    @Binding var text: String; @ObservedObject var windowKeyState: WindowKeyStateTracker
    var isEnabled: Bool; var onMoveDownToResults, onEscapeToEditor, onFocusTraversal: (() -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text, onMoveDownToResults: onMoveDownToResults,
                    onEscapeToEditor: onEscapeToEditor, onFocusTraversal: onFocusTraversal)
    }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text), focus = WorkspaceSearchFieldFocus.self
        field.isBordered = false; field.isBezeled = false; field.drawsBackground = false; field.focusRingType = .default
        field.font = NSFont.systemFont(ofSize: NSFont.systemFontSize); field.placeholderString = focus.placeholder
        field.setAccessibilityLabel(focus.accessibilityLabel)
        field.setAccessibilityIdentifier(focus.accessibilityIdentifier)
        field.delegate = context.coordinator; field.isEditable = isEnabled; field.isSelectable = true; return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coord = context.coordinator; coord.text = $text; coord.onMoveDownToResults = onMoveDownToResults
        coord.onEscapeToEditor = onEscapeToEditor; coord.onFocusTraversal = onFocusTraversal
        coord.applyExternalText(text, to: field)
        field.isEditable = isEnabled; field.placeholderString = WorkspaceSearchFieldFocus.placeholder
        if let win = field.window { windowKeyState.attach(to: win) }; windowKeyState.bindSearchField(field)
    }

    @MainActor final class Coordinator: SourceTextFieldCoordinator {
        var onMoveDownToResults, onEscapeToEditor, onFocusTraversal: (() -> Void)?
        init(
            text: Binding<String>, onMoveDownToResults: (() -> Void)?,
            onEscapeToEditor: (() -> Void)?, onFocusTraversal: (() -> Void)?
        ) {
            self.onMoveDownToResults = onMoveDownToResults; self.onEscapeToEditor = onEscapeToEditor
            self.onFocusTraversal = onFocusTraversal; super.init(text: text)
        }

        func control(_: NSControl, textView: NSTextView, doCommandBy cmd: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if cmd == #selector(NSResponder.moveDown(_:)), let cb = onMoveDownToResults { cb(); return true }
            if cmd == #selector(NSResponder.cancelOperation(_:)), let cb = onEscapeToEditor { cb(); return true }
            if cmd == #selector(NSResponder.insertTab(_:)) || cmd == #selector(NSResponder.insertBacktab(_:)) {
                onFocusTraversal?()
            }
            return false
        }
    }
}

enum WorkspaceSearchResultsKeyCommand { case moveUp, moveDown, activate, escape }

@MainActor final class WorkspaceSearchKeyRouterController: ObservableObject {
    fileprivate weak var view: WorkspaceSearchKeyRouterView?
    var isFirstResponder: Bool {
        view.map { $0.window?.firstResponder === $0 } ?? false
    }

    func requestFocus() -> Bool {
        guard let view, let win = view.window else { return false }
        return win.makeFirstResponder(view) && win.firstResponder === view
    }
}

final class WorkspaceSearchKeyRouterView: NSView {
    var onCommand: ((WorkspaceSearchResultsKeyCommand) -> Void)?; var onFocusTraversal: (() -> Void)?
    override var acceptsFirstResponder: Bool {
        true
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func keyDown(with event: NSEvent) {
        interpretKeyEvents([event])
    }

    override func doCommand(by sel: Selector) {
        switch sel {
        case #selector(moveUp(_:)): onCommand?(.moveUp)
        case #selector(moveDown(_:)): onCommand?(.moveDown)
        case #selector(insertNewline(_:)): onCommand?(.activate)
        case #selector(cancelOperation(_:)): onCommand?(.escape)
        case #selector(insertTab(_:)): onFocusTraversal?(); window?.selectNextKeyView(self)
        case #selector(insertBacktab(_:)): onFocusTraversal?(); window?.selectPreviousKeyView(self)
        default: super.doCommand(by: sel)
        }
    }
}

@MainActor final class WorkspaceSearchFocusAttemptController {
    enum AttemptKind: Equatable { case requestedFocus, forcedHandoff }
    private var task: Task<Void, Never>?, kind: AttemptKind?, token: UInt64?, activeInst: UInt64?, seq: UInt64 = 0

    @discardableResult func replace(
        kind: AttemptKind? = nil, token: UInt64? = nil, operation: @escaping @MainActor () async -> Void
    ) -> Bool {
        if kind != nil, self.kind == kind, self.token == token, task != nil { return false }
        task?.cancel(); self.kind = kind; self.token = token; seq &+= 1; let inst = seq; activeInst = inst
        task = Task { @MainActor in
            await operation()
            if activeInst == inst { task = nil; self.kind = nil; self.token = nil; activeInst = nil }
        }
        return true
    }

    func cancel(kind expected: AttemptKind? = nil) {
        if let expected, kind != expected { return }
        task?.cancel(); task = nil; kind = nil; token = nil; activeInst = nil
    }

    deinit { task?.cancel() }
}

extension WorkspaceSearchSidebar {
    var resultsList: some View {
        let acc = WorkspaceSearchAccessibility.self
        let sel = Binding<WorkspaceSearchResultRowID?>(get: { selectedResultRowID }, set: { val in
            let changed = val != selectedResultRowID; selectedResultRowID = val
            if val != nil {
                rt.focusAttempt.cancel(); setHandoffPending(false); if changed { rt.intentToken &+= 1 }
                isResultsFocused = true; rt.isResultsRoutingReady = resultsKeyRouter.requestFocus()
            }
            publishProbe()
        })
        let key: (WorkspaceSearchResultsKeyCommand) -> KeyPress.Result = { cmd in
            guard isResultsFocused else { return .ignored }; handleCommand(cmd); return .handled
        }
        let routerBox = NSViewBox(make: WorkspaceSearchKeyRouterView.init) { vw in
            vw.onCommand = handleCommand; vw.onFocusTraversal = cancelHandoffForTraversal; resultsKeyRouter.view = vw
        }
        return List(selection: sel) {
            statusRows
            if !presentation.banners.isEmpty {
                Section { ForEach(presentation.banners) { bannerView($0) } }.accessibilityIdentifier(acc.banners)
            }
            ForEach(presentation.sections) { sec in
                Section { ForEach(sec.rows) { resultRow($0, section: sec) } } header: { sectionHeader(sec) }
            }
        }.listStyle(.sidebar).scrollContentBackground(.hidden)
            .accessibilityIdentifier(acc.resultsList).accessibilityLabel("Search results")
            .focusable(presentation.sections.contains { !$0.rows.isEmpty })
            .onKeyPress(.upArrow) { key(.moveUp) }.onKeyPress(.downArrow) { key(.moveDown) }
            .onKeyPress(.return) { key(.activate) }.onKeyPress(.escape) { key(.escape) }.background(routerBox)
    }

    @ViewBuilder var statusRows: some View {
        let acc = WorkspaceSearchAccessibility.self, label = acc.statusLabel(presentation.status)
        switch presentation.status {
        case .hidden: EmptyView()
        case let .prompt(msg): statusRow(msg, label: label)
        case .waiting: statusRow("Waiting to search…", label: label)
        case let .searching(done, total):
            statusRow(total > 0 ? "Searching \(done)/\(total)…" : "Searching…", label: label, progress: true)
        case .noResults: statusRow("No Results", label: label)
        case let .validationFailure(msg): statusRow(msg, label: label, error: true)
        case let .serviceFailure(msg):
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(msg).font(.callout).foregroundStyle(.red)
                        .accessibilityIdentifier(acc.status).accessibilityLabel(label ?? msg)
                    if presentation.showsRetry {
                        Button("Retry") {
                            if appState.windowState.workspaceSearchState.activeQuery != nil {
                                appState.restartActiveWorkspaceSearchWithFreshOverlays()
                            } else { appState.publishWorkspaceSearchQueryFromUI() }
                        }.buttonStyle(.bordered).accessibilityIdentifier(acc.retry).accessibilityLabel("Retry search")
                    }
                }
            }
        }
    }

    func statusRow(_ msg: String, label: String?, progress: Bool = false, error: Bool = false) -> some View {
        Section {
            HStack(spacing: 8) {
                if progress { ProgressView().controlSize(.small).accessibilityHidden(true) }
                Text(msg).font(.callout).foregroundStyle(error ? .red : .secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.accessibilityElement(children: .combine).accessibilityIdentifier(WorkspaceSearchAccessibility.status)
                .accessibilityLabel(label ?? msg)
        }
    }

    func bannerView(_ banner: WorkspaceSearchBanner) -> some View {
        Group {
            switch banner {
            case let .skipped(count, lines, omitted):
                VStack(alignment: .leading, spacing: 4) {
                    let base = "Skipped \(count) file\(count == 1 ? "" : "s")"
                    Text(omitted > 0 ? "\(base) (\(omitted) detail\(omitted == 1 ? "" : "s") omitted)" : base)
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(Array(lines.prefix(8).enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                    if lines.count > 8 {
                        let more = lines.count - 8
                        Text("…and \(more) more detail\(more == 1 ? "" : "s")").font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }.padding(.vertical, 2).accessibilityElement(children: .combine)
            case .globalTruncation:
                Label("Results truncated (global match limit)", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            case let .perFileTruncation(count):
                Label("Results truncated in \(count) file\(count == 1 ? "" : "s")",
                      systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
        }.accessibilityIdentifier("plainsong.workspaceSearch.banner.\(banner.id)")
            .accessibilityLabel(WorkspaceSearchAccessibility.bannerLabel(banner))
    }

    func sectionHeader(_ sec: WorkspaceSearchResultFileSectionModel) -> some View {
        let parts = sec.relativePath.split(separator: "/", omittingEmptySubsequences: true)
        let name = parts.last.map(String.init) ?? sec.relativePath, folder = parts.dropLast().joined(separator: "/")
        let hex = sec.id.pathUTF8.map { String(format: "%02x", $0) }.joined()
        var accParts = [sec.relativePath, "\(sec.matchCount) match\(sec.matchCount == 1 ? "" : "es")"]
        if sec.isTruncated { accParts.append("truncated") }; if !sec.canActivate { accParts.append("unavailable") }
        return HStack(spacing: 6) {
            Image(systemName: "doc.text").foregroundStyle(.secondary).accessibilityHidden(true)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1).layoutPriority(1)
                if !folder.isEmpty {
                    Text(folder).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }.textCase(nil).help(sec.relativePath)
            Spacer(minLength: 4)
            Text("\(sec.matchCount)").font(.caption.weight(.medium).monospacedDigit()).foregroundStyle(.secondary)
                .padding(.horizontal, 6).padding(.vertical, 1).background(.quaternary, in: Capsule())
            if sec.isTruncated {
                Image(systemName: "ellipsis.circle").font(.caption).foregroundStyle(.orange)
                    .accessibilityLabel("Truncated").help("Matches truncated in this file")
            }
            if !sec.canActivate {
                Image(systemName: "nosign").font(.caption2).foregroundStyle(.tertiary)
                    .accessibilityLabel("Unavailable").help("This result can’t be opened")
            }
        }.accessibilityElement(children: .combine)
            .accessibilityIdentifier("plainsong.workspaceSearch.section.\(hex).g\(sec.id.queryGeneration)")
            .accessibilityLabel(accParts.joined(separator: ", "))
    }

    func resultRow(
        _ row: WorkspaceSearchResultRowModel, section sec: WorkspaceSearchResultFileSectionModel
    ) -> some View {
        let acc = WorkspaceSearchAccessibility.self
        let traits: AccessibilityTraits = (row.canActivate ? AccessibilityTraits.isButton : [])
            .union(selectedResultRowID == row.id ? .isSelected : [])
        return Button {
            guard row.canActivate else { return }; selectedResultRowID = row.id; activateRow(row.id)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(row.lineNumber)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(minWidth: 28, alignment: .trailing)
                Text(WorkspaceSearchSnippetHighlight.attributedSnippet(row.snippet, matchRange: row.previewMatchRange))
                    .font(.callout).lineLimit(2).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.contentShape(Rectangle()).opacity(row.canActivate ? 1 : 0.55)
        }.buttonStyle(.plain).disabled(!row.canActivate).tag(row.id)
            .help(row
                .canActivate ? "Open \(sec.relativePath) at line \(row.lineNumber)" : "This result can’t be opened")
            .accessibilityIdentifier(acc.row(row.id))
            .accessibilityLabel(acc.rowLabel(relativePath: sec.relativePath, lineNumber: row.lineNumber,
                                             snippet: row.snippet))
            .accessibilityValue(acc.rowValue(canActivate: row.canActivate)).accessibilityAddTraits(traits)
    }

    func handleCommand(_ command: WorkspaceSearchResultsKeyCommand) {
        switch command {
        case .moveUp, .moveDown:
            let act: WorkspaceSearchSelectionAction = command == .moveUp ? .moveUp : .moveDown
            selectedResultRowID = WorkspaceSearchSelectionNavigation.reduce(
                selection: selectedResultRowID, action: act,
                orderedIDs: WorkspaceSearchSelectionNavigation.orderedRowIDs(in: presentation),
                queryGeneration: appState.windowState.workspaceSearchState.queryGeneration
            )
            emitDebug(.reducer(act)); emitDebug(.publish(resultsFocused: resultsKeyRouter.isFirstResponder))
        case .activate: if let id = selectedResultRowID { activateRow(id) }
        case .escape:
            if rt.isHandoffPending { escapeToEditor(); return }
            setHandoffPending(true); lowerResultsFocus(); emitDebug(.escape("query"))
            scheduleFocusAttempt(forceQueryField: true)
        }
    }

    func activateRow(_ rowID: WorkspaceSearchResultRowID) {
        let hit = WorkspaceSearchResultsPresenter.activationLookup(
            rowID: rowID, searchState: appState.windowState.workspaceSearchState
        )
        let ok = hit.map {
            appState.activateWorkspaceSearchResult(context: $0.context, fileResult: $0.fileResult, match: $0.match)
        } ?? false
        setHandoffPending(false); emitDebug(.activation(ok ? "restoring" : "rejected", bump: true))
        rt.focusAttempt.cancel(); rt.intentToken &+= 1
        guard ok else {
            rt.restoration.cancel(); isResultsFocused = true
            rt.isResultsRoutingReady = resultsKeyRouter.requestFocus(); publishProbe(); emitDebug(.focusSurface); return
        }
        let token = rt.intentToken, epoch = rt.lifecycleEpoch, tracker = windowKeyState
        rt.isResultsRoutingReady = false; isResultsFocused = false; publishProbe(); emitDebug(.focusSurface)
        rt.restoration.replace {
            let isCurrent: @MainActor () -> Bool = {
                !Task.isCancelled && rt.intentToken == token && rt.lifecycleEpoch == epoch
            }
            guard await restoreResultsFocus(tracker: tracker, isCurrent: isCurrent) else { return }
            rt.isResultsRoutingReady = true; emitDebug(.activation("results", bump: false))
            publishProbe(); emitDebug(.focusSurface)
        }
    }

    private func restoreResultsFocus(
        tracker: WindowKeyStateTracker, isCurrent: @escaping @MainActor () -> Bool
    ) async -> Bool {
        guard isCurrent() else { return false }
        let hasEditor = tracker.window?.contentView?.firstSubview {
            $0.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier
        } != nil
        if !hasEditor {
            await Task.yield(); guard isCurrent() else { return false }
            isResultsFocused = true; return resultsKeyRouter.requestFocus()
        }
        let wait: (Int, @escaping @MainActor () -> Bool) async -> Bool = { req, check in
            var streak = 0, ok = false
            await AppKitFocusCoordinator.settle(observeWindow: tracker.window) {
                guard isCurrent() else { return .done }
                streak = check() ? streak + 1 : 0; if streak >= req { ok = true; return .done }; return .retry
            }
            return ok
        }
        guard await wait(1, { tracker.window?.isMarkdownEditorFirstResponder == true }) else { return false }
        await Task.yield(); guard isCurrent(),
                                  tracker.window?.isMarkdownEditorFirstResponder == true else { return false }
        isResultsFocused = true; guard resultsKeyRouter.requestFocus() else { return false }
        return await wait(2) { resultsKeyRouter.isFirstResponder }
    }
}
