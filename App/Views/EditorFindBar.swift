import AppKit
import EditorKit
import MarkdownCore
import SwiftUI

struct EditorFindBar: View {
    @EnvironmentObject private var appState: AppState
    @FocusState private var chromeFocus: EditorFindChromeFocus?
    @StateObject private var windowBridge = EditorFindBarWindowBridge()

    var body: some View {
        let app = appState, ui = app.editorFindHost.ui, acc = EditorFindAccessibility.self
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                EditorFindBarButton(
                    title: "", identifier: acc.replaceDisclosure,
                    accessibilityLabel: ui.isReplaceExpanded ? "Hide Replace" : "Show Replace",
                    style: .disclosure(isExpanded: ui.isReplaceExpanded),
                    onEscape: { app.closeEditorFindBarFromExitCommand() },
                    action: { _ in app.setEditorReplaceExpanded(!ui.isReplaceExpanded) }
                ).fixedSize()
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                EditorFindQueryField(
                    text: .init(
                        get: { app.editorFindHost.ui.queryText },
                        set: { app.handleEditorFindQueryTextChange($0) }
                    ),
                    focusRequestID: ui.focusRequestID, isEnabled: true,
                    readFocusSnapshot: { app.editorFindHost.ui.focusSnapshot },
                    markFocusApplied: { app.markEditorFindFocusApplied($0) },
                    markSelectAllApplied: { app.markEditorFindSelectAllApplied($0) },
                    onSubmit: { app.stepEditorFindFromBarControl(.next) }, onEscape: { app.closeEditorFindBar() },
                    onReplaceOwnerMount: { app.trackReplaceMarkedTextOwner($0, mounted: true) },
                    onReplaceOwnerUnmount: { app.trackReplaceMarkedTextOwner($0, mounted: false) }
                ).frame(minWidth: 160, idealWidth: 220, maxWidth: 320).frame(height: 24)
                Toggle(isOn: .init(get: { app.editorFindHost.ui.matchCase }, set: { app.setEditorFindMatchCase($0) })) {
                    Text("Aa").font(.caption.weight(.semibold))
                }.toggleStyle(.button).focused($chromeFocus, equals: .matchCase)
                    .accessibilityIdentifier(acc.matchCase).accessibilityLabel("Match case")
                Toggle(isOn: .init(
                    get: { app.editorFindHost.ui.wholeWord }, set: { app.updateEditorFindOption(\.wholeWord, to: $0) }
                )) { Image(systemName: "text.word.spacing") }.toggleStyle(.button)
                    .focused($chromeFocus, equals: .wholeWord).accessibilityIdentifier(acc.wholeWord)
                    .accessibilityLabel("Whole word")
                Text(ui.hasActiveQuery ? ui.matchCounterText : " ")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(minWidth: 72, alignment: .trailing).opacity(ui.hasActiveQuery ? 1 : 0)
                    .accessibilityIdentifier(acc.matchCounter).accessibilityLabel("Find match counter")
                    .accessibilityValue(ui.hasActiveQuery ? ui.matchCounterText : "")
                    .accessibilityHidden(!ui.hasActiveQuery)
                if ui.hasActiveQuery, ui.isTruncated {
                    Label("Truncated", systemImage: "exclamationmark.triangle").font(.caption2).foregroundStyle(.orange)
                        .accessibilityIdentifier(acc.truncatedIndicator)
                        .accessibilityLabel("Results truncated at match ceiling")
                        .accessibilityValue("Results truncated at match ceiling")
                }
                Button { app.stepEditorFindFromBarControl(.previous) } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(.borderless).focused($chromeFocus, equals: .previous)
                    .accessibilityIdentifier(acc.previousButton).accessibilityLabel("Find previous")
                    .disabled(!ui.hasActiveQuery)
                Button { app.stepEditorFindFromBarControl(.next) } label: { Image(systemName: "chevron.down") }
                    .buttonStyle(.borderless).focused($chromeFocus, equals: .next)
                    .accessibilityIdentifier(acc.nextButton).accessibilityLabel("Find next")
                    .disabled(!ui.hasActiveQuery)
                Button("Done") { app.closeEditorFindBar() }
                    .focused($chromeFocus, equals: .done).accessibilityIdentifier(acc.doneButton)
            }
            if ui.isReplaceExpanded { EditorReplaceRow(model: .init(appState: app), appState: app).equatable() }
        }
        .padding(.horizontal, 12).padding(.vertical, 6).background(.bar)
        .accessibilityElement(children: .contain).accessibilityIdentifier(acc.bar)
        .onExitCommand { app.closeEditorFindBarFromExitCommand() }
        .background(EditorFindBarWindowReader(bridge: windowBridge))
        .onChange(of: chromeFocus) { _, focus in app.setEditorFindChromeFocus(
            focus,
            inWindowNumber: windowBridge.windowNumber
        ) }
        .onChange(of: windowBridge.windowNumber) { previous, number in
            guard chromeFocus != nil else { return }
            app.setEditorFindChromeFocus(nil, inWindowNumber: previous)
            app.setEditorFindChromeFocus(chromeFocus, inWindowNumber: number)
        }
        .onDisappear {
            app.setEditorFindChromeFocus(
                nil,
                inWindowNumber: windowBridge.windowNumber ?? windowBridge.lastAttachedWindowNumber
            )
        }
    }
}

struct EditorReplaceRowModel: Equatable {
    let replacementText: String; let replacementValidity: EditorReplaceValueValidity
    let hasActiveQuery, isTruncated: Bool; let activity: EditorReplaceActivity; let status: EditorReplaceStatus?

    @MainActor
    init(appState: AppState) {
        let host = appState.editorFindHost, ui = host.ui
        replacementText = ui.replacementText; replacementValidity = ui.replacementValidity
        hasActiveQuery = host.controller.query.map { !$0.pattern.isEmpty } ?? false
        isTruncated = ui.isTruncated; activity = appState.editorReplaceActivity; status = host.replaceStatus
        #if DEBUG
            if activity == .applying || status != nil {
                let sig = "activity=\(activity) status=\(status?.text ?? "nil")"
                if host.lastTracedRowModelSignature != sig {
                    host.lastTracedRowModelSignature = sig; host.traceReplaceBarAction("rowModel \(sig)")
                }
            }
        #endif
    }
}

struct EditorReplaceRow: View, Equatable {
    let model: EditorReplaceRowModel; let appState: AppState

    nonisolated static func == (lhs: EditorReplaceRow, rhs: EditorReplaceRow) -> Bool {
        lhs.model == rhs.model && lhs.appState === rhs.appState
    }

    var body: some View {
        let app = appState, acc = EditorFindAccessibility.self
        let fieldError = EditorReplaceStatusText.fieldError(model.replacementValidity)
        let disabled = !model.hasActiveQuery || fieldError != nil
        let escape = { app.closeEditorFindBarFromExitCommand() }
        let handOff: (String) -> (NSWindow) -> Void = { id in
            { app.handOffEditorReplaceFocus(fromRemoved: id, in: $0) }
        }
        HStack(spacing: 8) {
            symbol("arrow.left.arrow.right")
            EditorReplaceField(
                text: .init(
                    get: { app.editorFindHost.ui.replacementText },
                    set: { app.handleEditorReplaceTextChange($0) }
                ),
                errorText: fieldError, onSubmit: { app.replaceFromEditorReplaceBar(in: $0) },
                onEscape: { app.closeEditorFindBar() },
                onOwnerMount: { app.trackReplaceMarkedTextOwner($0, mounted: true) },
                onOwnerUnmount: { app.trackReplaceMarkedTextOwner($0, mounted: false) },
                onRemovalWhileFocused: handOff(acc.replacementField)
            ).frame(minWidth: 160, idealWidth: 220, maxWidth: 320).frame(height: 24)
            if let fieldError {
                symbol("exclamationmark.circle")
                EditorFindBarLabel(text: fieldError, identifier: acc.replacementFieldError)
            }
            EditorFindBarButton(
                title: "Replace", identifier: acc.replaceButton,
                accessibilityHelp: "Replaces the current match and moves to the next", isEnabled: !disabled,
                onRemovalWhileFocused: handOff(acc.replaceButton), onEscape: escape
            ) { app.replaceFromEditorReplaceBar(in: $0) }.fixedSize()
            EditorFindBarButton(
                title: "Replace All", identifier: acc.replaceAllButton,
                accessibilityHelp: "Replaces every match in this document as one undo step", isEnabled: !disabled,
                onRemovalWhileFocused: handOff(acc.replaceAllButton), onEscape: escape
            ) { app.replaceAllFromEditorReplaceBar(in: $0) }.fixedSize()
            if let text = EditorReplaceStatusText.progress(model.activity) {
                symbol(model.activity == .applying ? "hourglass" : "clock.arrow.circlepath")
                EditorFindBarLabel(text: text, identifier: acc.replaceProgress, isSecondary: true)
                if case .preparing = model.activity {
                    EditorFindBarButton(
                        title: "Cancel", identifier: acc.replaceCancelButton, accessibilityLabel: "Cancel Replace All",
                        onRemovalWhileFocused: handOff(acc.replaceCancelButton), onEscape: escape
                    ) { _ in if app.editorFindHost.replaceBatch.isPreparing { app.cancelEditorReplaceAll() } }
                        .fixedSize()
                }
            } else if let status = model.status, status.kind != .overflow {
                symbol(status.kind == .blocked ? (status.isTransient ? "clock" : "lock")
                    : status.kind == .result ? "checkmark.circle" : "info.circle")
                EditorFindBarLabel(
                    text: status.text,
                    identifier: status.kind == .blocked ? acc.replaceBlockedReason : acc.replaceStatus
                )
            }
            if model.hasActiveQuery, model.isTruncated || model.status?.kind == .overflow {
                symbol("exclamationmark.triangle")
                EditorFindBarLabel(text: EditorReplaceStatusText.overflow, identifier: acc.replaceOverflow)
            }
            Spacer(minLength: 0)
        }.accessibilityElement(children: .contain).accessibilityIdentifier(acc.replaceRow)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name).foregroundStyle(.secondary).accessibilityHidden(true)
    }
}
