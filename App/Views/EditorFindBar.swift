import AppKit
import EditorKit
import MarkdownCore
import SwiftUI

struct EditorFindBar: View {
    @EnvironmentObject private var appState: AppState
    @FocusState private var chromeFocus: EditorFindChromeFocus?
    @StateObject private var windowBridge = EditorFindBarWindowBridge()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            findRow
            if appState.editorFindHost.ui.isReplaceExpanded {
                EditorReplaceRow(model: EditorReplaceRowModel(appState: appState), appState: appState)
                    .equatable()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(EditorFindAccessibility.bar)
        .onExitCommand { appState.closeEditorFindBarFromExitCommand() }
        .background(EditorFindBarWindowReader(bridge: windowBridge))
        .onChange(of: chromeFocus) { _, focus in
            appState.setEditorFindChromeFocus(focus, inWindowNumber: windowBridge.windowNumber)
        }
        .onChange(of: windowBridge.windowNumber) { previous, number in
            guard chromeFocus != nil else { return }
            appState.setEditorFindChromeFocus(nil, inWindowNumber: previous)
            appState.setEditorFindChromeFocus(chromeFocus, inWindowNumber: number)
        }
        .onDisappear {
            appState.setEditorFindChromeFocus(
                nil,
                inWindowNumber: windowBridge.windowNumber ?? windowBridge.lastAttachedWindowNumber
            )
        }
    }

    private var findRow: some View {
        let ui = appState.editorFindHost.ui
        return HStack(spacing: 8) {
            EditorFindBarButton(
                title: "",
                identifier: EditorFindAccessibility.replaceDisclosure,
                accessibilityLabel: ui.isReplaceExpanded ? "Hide Replace" : "Show Replace",
                style: .disclosure(isExpanded: ui.isReplaceExpanded),
                onEscape: { appState.closeEditorFindBarFromExitCommand() },
                action: { _ in appState.toggleEditorReplaceExpanded() }
            )
            .fixedSize()

            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            EditorFindQueryField(
                text: Binding(
                    get: { appState.editorFindHost.ui.queryText },
                    set: { appState.handleEditorFindQueryTextChange($0) }
                ),
                focusRequestID: ui.focusRequestID,
                isEnabled: true,
                readFocusSnapshot: { appState.editorFindHost.ui.focusSnapshot },
                markFocusApplied: { appState.markEditorFindFocusApplied($0) },
                markSelectAllApplied: { appState.markEditorFindSelectAllApplied($0) },
                onSubmit: { appState.stepEditorFindFromBarControl(.next) },
                onEscape: { appState.closeEditorFindBar() },
                onReplaceOwnerMount: { field in
                    appState.editorFindHost.replaceMarkedTextOwners.register(field)
                    appState.advanceEditorReplaceAuthorityGeneration()
                },
                onReplaceOwnerUnmount: { field in
                    appState.editorFindHost.replaceMarkedTextOwners.unregister(field)
                    appState.advanceEditorReplaceAuthorityGeneration()
                }
            )
            .frame(minWidth: 160, idealWidth: 220, maxWidth: 320)
            .frame(height: 24)

            Toggle(isOn: Binding(
                get: { appState.editorFindHost.ui.matchCase },
                set: { appState.setEditorFindMatchCase($0) }
            )) { Text("Aa").font(.caption.weight(.semibold)) }
                .toggleStyle(.button)
                .focused($chromeFocus, equals: .matchCase)
                .accessibilityIdentifier(EditorFindAccessibility.matchCase)
                .accessibilityLabel("Match case")

            Toggle(isOn: Binding(
                get: { appState.editorFindHost.ui.wholeWord },
                set: { appState.setEditorFindWholeWord($0) }
            )) { Image(systemName: "text.word.spacing") }
                .toggleStyle(.button)
                .focused($chromeFocus, equals: .wholeWord)
                .accessibilityIdentifier(EditorFindAccessibility.wholeWord)
                .accessibilityLabel("Whole word")

            Text(ui.hasActiveQuery ? ui.matchCounterText : " ")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 72, alignment: .trailing)
                .opacity(ui.hasActiveQuery ? 1 : 0)
                .accessibilityIdentifier(EditorFindAccessibility.matchCounter)
                .accessibilityLabel("Find match counter")
                .accessibilityValue(ui.hasActiveQuery ? ui.matchCounterText : "")
                .accessibilityHidden(!ui.hasActiveQuery)

            if ui.hasActiveQuery, ui.isTruncated {
                Label("Truncated", systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier(EditorFindAccessibility.truncatedIndicator)
                    .accessibilityLabel("Results truncated at match ceiling")
                    .accessibilityValue("Results truncated at match ceiling")
            }

            Button { appState.stepEditorFindFromBarControl(.previous) } label: { Image(systemName: "chevron.up") }
                .buttonStyle(.borderless)
                .focused($chromeFocus, equals: .previous)
                .accessibilityIdentifier(EditorFindAccessibility.previousButton)
                .accessibilityLabel("Find previous")
                .disabled(!ui.hasActiveQuery)

            Button { appState.stepEditorFindFromBarControl(.next) } label: { Image(systemName: "chevron.down") }
                .buttonStyle(.borderless)
                .focused($chromeFocus, equals: .next)
                .accessibilityIdentifier(EditorFindAccessibility.nextButton)
                .accessibilityLabel("Find next")
                .disabled(!ui.hasActiveQuery)

            Button("Done") { appState.closeEditorFindBar() }
                .focused($chromeFocus, equals: .done)
                .accessibilityIdentifier(EditorFindAccessibility.doneButton)
        }
    }
}

struct EditorReplaceRowModel: Equatable {
    let replacementText: String
    let replacementValidity: EditorReplaceValueValidity
    let hasActiveQuery: Bool
    let isTruncated: Bool
    let activity: EditorReplaceActivity
    let status: EditorReplaceStatus?

    @MainActor
    init(appState: AppState) {
        let ui = appState.editorFindHost.ui
        replacementText = ui.replacementText
        replacementValidity = ui.replacementValidity
        hasActiveQuery = appState.editorReplaceHasQuery
        isTruncated = ui.isTruncated
        activity = appState.editorReplaceActivity
        status = appState.editorFindHost.replaceStatus
        #if DEBUG
            if activity == .applying || status != nil {
                let signature = "activity=\(activity) status=\(status?.text ?? "nil")"
                if appState.editorFindHost.lastTracedRowModelSignature != signature {
                    appState.editorFindHost.lastTracedRowModelSignature = signature
                    appState.editorFindHost.traceReplaceBarAction("rowModel \(signature)")
                }
            }
        #endif
    }
}

struct EditorReplaceRow: View, Equatable {
    let model: EditorReplaceRowModel
    let appState: AppState

    nonisolated static func == (lhs: EditorReplaceRow, rhs: EditorReplaceRow) -> Bool {
        lhs.model == rhs.model && lhs.appState === rhs.appState
    }

    var body: some View {
        let fieldError = EditorReplaceStatusText.fieldError(model.replacementValidity)
        let actionsDisabled = !model.hasActiveQuery || fieldError != nil

        HStack(spacing: 8) {
            symbol("arrow.left.arrow.right")
            EditorReplaceField(
                text: Binding(
                    get: { appState.editorFindHost.ui.replacementText },
                    set: { appState.handleEditorReplaceTextChange($0) }
                ),
                errorText: fieldError,
                onSubmit: { appState.replaceFromEditorReplaceBar(in: $0) },
                onEscape: { appState.closeEditorFindBar() },
                onOwnerMount: { field in
                    appState.editorFindHost.replaceMarkedTextOwners.register(field)
                    appState.advanceEditorReplaceAuthorityGeneration()
                },
                onOwnerUnmount: { field in
                    appState.editorFindHost.replaceMarkedTextOwners.unregister(field)
                    appState.advanceEditorReplaceAuthorityGeneration()
                },
                onRemovalWhileFocused: handOff(EditorFindAccessibility.replacementField)
            )
            .frame(minWidth: 160, idealWidth: 220, maxWidth: 320)
            .frame(height: 24)

            if let fieldError {
                symbol("exclamationmark.circle")
                EditorFindBarLabel(text: fieldError, identifier: EditorFindAccessibility.replacementFieldError)
            }

            EditorFindBarButton(
                title: "Replace",
                identifier: EditorFindAccessibility.replaceButton,
                accessibilityHelp: "Replaces the current match and moves to the next",
                isEnabled: !actionsDisabled,
                onRemovalWhileFocused: handOff(EditorFindAccessibility.replaceButton),
                onEscape: escape
            ) { appState.replaceFromEditorReplaceBar(in: $0) }
                .fixedSize()

            EditorFindBarButton(
                title: "Replace All",
                identifier: EditorFindAccessibility.replaceAllButton,
                accessibilityHelp: "Replaces every match in this document as one undo step",
                isEnabled: !actionsDisabled,
                onRemovalWhileFocused: handOff(EditorFindAccessibility.replaceAllButton),
                onEscape: escape
            ) { appState.replaceAllFromEditorReplaceBar(in: $0) }
                .fixedSize()

            activityView(model.activity)
            if model.activity == .idle { statusView(model.status) }
            if model.hasActiveQuery, model.isTruncated || model.status?.kind == .overflow {
                symbol("exclamationmark.triangle")
                EditorFindBarLabel(
                    text: EditorReplaceStatusText.overflow,
                    identifier: EditorFindAccessibility.replaceOverflow
                )
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(EditorFindAccessibility.replaceRow)
    }

    private var escape: () -> Void {
        { [appState] in appState.closeEditorFindBarFromExitCommand() }
    }

    private func handOff(_ identifier: String) -> (NSWindow) -> Void {
        { [appState] window in appState.handOffEditorReplaceFocus(fromRemoved: identifier, in: window) }
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name).foregroundStyle(.secondary).accessibilityHidden(true)
    }

    @ViewBuilder
    private func activityView(_ activity: EditorReplaceActivity) -> some View {
        if let text = EditorReplaceStatusText.progress(activity) {
            symbol(activity == .applying ? "hourglass" : "clock.arrow.circlepath")
            EditorFindBarLabel(text: text, identifier: EditorFindAccessibility.replaceProgress, isSecondary: true)
            if case .preparing = activity {
                EditorFindBarButton(
                    title: "Cancel",
                    identifier: EditorFindAccessibility.replaceCancelButton,
                    accessibilityLabel: "Cancel Replace All",
                    onRemovalWhileFocused: handOff(EditorFindAccessibility.replaceCancelButton),
                    onEscape: escape
                ) { _ in appState.cancelEditorReplaceAllFromBar() }
                    .fixedSize()
            }
        }
    }

    @ViewBuilder
    private func statusView(_ status: EditorReplaceStatus?) -> some View {
        if let status {
            switch status.kind {
            case .blocked:
                symbol(status.isTransient ? "clock" : "lock")
                EditorFindBarLabel(text: status.text, identifier: EditorFindAccessibility.replaceBlockedReason)
            case .result, .refusal:
                symbol(status.kind == .result ? "checkmark.circle" : "info.circle")
                EditorFindBarLabel(text: status.text, identifier: EditorFindAccessibility.replaceStatus)
            case .overflow:
                EmptyView()
            }
        }
    }
}

@MainActor
final class EditorFindBarWindowBridge: ObservableObject {
    @Published private(set) var windowNumber: Int?
    private(set) var lastAttachedWindowNumber: Int?
    private var desiredWindowNumber: Int?
    private var generation: UInt64 = 0
    private var publishTask: Task<Void, Never>?

    func attach(to window: NSWindow?) {
        let number = window?.windowNumber
        guard desiredWindowNumber != number else { return }
        desiredWindowNumber = number
        generation &+= 1
        let scheduled = generation
        publishTask?.cancel()
        publishTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, scheduled == generation else { return }
            publishTask = nil
            guard windowNumber != number else { return }
            windowNumber = number
            if let number { lastAttachedWindowNumber = number }
        }
    }
}

struct EditorFindBarWindowReader: NSViewRepresentable {
    @ObservedObject var bridge: EditorFindBarWindowBridge

    func makeNSView(context _: Context) -> EditorFindBarWindowProbeView {
        let view = EditorFindBarWindowProbeView()
        view.bridge = bridge
        return view
    }

    func updateNSView(_ nsView: EditorFindBarWindowProbeView, context _: Context) {
        nsView.bridge = bridge
        bridge.attach(to: nsView.window)
    }

    static func dismantleNSView(_ nsView: EditorFindBarWindowProbeView, coordinator _: ()) {
        nsView.bridge?.attach(to: nil)
        nsView.bridge = nil
    }
}

final class EditorFindBarWindowProbeView: NSView {
    weak var bridge: EditorFindBarWindowBridge?
    override var intrinsicContentSize: NSSize {
        .zero
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        bridge?.attach(to: window)
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        bridge?.attach(to: window)
    }
}
