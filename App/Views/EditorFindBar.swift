import AppKit
import EditorKit
import MarkdownCore
import SwiftUI

/// Find bar chrome in the editor pane (fixed HStack shell; not NavigationSplitView).
///
/// The toggles and buttons are plain SwiftUI, so AppKit cannot tell which of them holds
/// keyboard focus — macOS flattens the bar and the editor into one hosting view. Their focus
/// is therefore reported to `AppState` through SwiftUI's own `FocusState`, purely as an
/// **observation** that keeps ⌘F / ⌘G / ⇧⌘G / ⌘E eligible while Full Keyboard Access is on
/// one of them. Focus for the query field is still *driven* by the owned AppKit
/// `NSTextField`, per the WS3C precedent against `FocusState`-driven focus.
struct EditorFindBar: View {
    @EnvironmentObject private var appState: AppState
    @FocusState private var chromeFocus: EditorFindChromeFocus?
    /// Window hosting *this* bar. Focus reports are tagged with it so a background window can
    /// neither grant eligibility in the key one nor clear the key one's live report.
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
            // The window is published a turn late, so focus may already have been reported
            // against no window (dropped) or against the previous one. Re-home it.
            guard chromeFocus != nil else { return }
            appState.setEditorFindChromeFocus(nil, inWindowNumber: previous)
            appState.setEditorFindChromeFocus(chromeFocus, inWindowNumber: number)
        }
        .onDisappear {
            // Scoped: this bar unmounting must not wipe another window's live report.
            // Falls back to the last attached window because the probe may already have
            // detached (publishing `nil`) before SwiftUI runs this.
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

            // Always reserve counter chrome so first-match appearance does not reflow
            // the HStack and remount the AppKit query field (which would drop focus).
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
                    // F9 probes `value`; the visible title is only "Truncated".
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

/// Everything the replacement row displays, as one comparable value.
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
        // Use editorReplaceHasQuery, not the session-derived ui.hasActiveQuery.
        hasActiveQuery = appState.editorReplaceHasQuery
        isTruncated = ui.isTruncated
        activity = appState.editorReplaceActivity
        status = appState.editorFindHost.replaceStatus
        #if DEBUG
            // Handoff 27b: Applying-frame diagnosis — `preparing` models churn per progress
            // update, so only the Applying transition and visible statuses are stamped,
            // and only on a change: a stable row model must not flood the 64-entry buffer.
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

/// The disclosed second row of the find bar (`docs/editor-replace-gates.md` §5.1).
///
/// Every state is text plus a symbol, never color alone, and each has a stable
/// `plainsong.editorFind.*` identifier. The buttons are owned AppKit controls
/// (`EditorFindBarButton`) that call App intents directly, as Next / Previous / Done do. They
/// stay enabled while a plan prepares, so a focused button never loses focus mid-action; a
/// second Replace All supersedes the first, as in PR G.
///
/// The row is an `Equatable` view over `EditorReplaceRowModel` and deliberately does not
/// observe `AppState`: unrelated publishes (editor keystrokes among them) compare one small
/// value and never re-evaluate the row or update its AppKit views.
struct EditorReplaceRow: View, Equatable {
    let model: EditorReplaceRowModel
    /// Intents only; never read for display.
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

    /// Decorative: the adjacent label's text carries the whole meaning.
    private func symbol(_ name: String) -> some View {
        Image(systemName: name).foregroundStyle(.secondary).accessibilityHidden(true)
    }

    @ViewBuilder
    private func activityView(_ activity: EditorReplaceActivity) -> some View {
        if let text = EditorReplaceStatusText.progress(activity) {
            symbol(activity == .applying ? "hourglass" : "clock.arrow.circlepath")
            EditorFindBarLabel(text: text, identifier: EditorFindAccessibility.replaceProgress, isSecondary: true)
            // Commit is synchronous and non-cancellable, so Cancel exists only while preparing.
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
                // The autosave's own disk inspection is momentary: a clock, not a lock.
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

/// Publishes the `NSWindow` hosting one find bar, so its chrome-focus reports can be scoped
/// to that window.
///
/// Mirrors `WindowKeyStateTracker`: the window is learned from an AppKit attachment callback
/// and published on the **next** main-actor turn. Never publish synchronously from
/// `updateNSView` — mutating observed state during a SwiftUI view update is undefined and
/// trips "Modifying state during view update".
@MainActor
final class EditorFindBarWindowBridge: ObservableObject {
    @Published private(set) var windowNumber: Int?
    /// Last window actually published. Survives detach so bar teardown can still address the
    /// report it made for that window after the probe has already reported `nil`.
    private(set) var lastAttachedWindowNumber: Int?
    /// What the latest `attach` asked for. Compared against **this**, never against the
    /// published value: publication is a turn late, so `attach(A)` then `attach(nil)` would
    /// otherwise see `windowNumber == nil`, skip scheduling, and let A's in-flight task
    /// publish a window that is no longer attached.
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

/// Installs a zero-size AppKit probe that binds `EditorFindBarWindowBridge` to the host window.
struct EditorFindBarWindowReader: NSViewRepresentable {
    @ObservedObject var bridge: EditorFindBarWindowBridge

    func makeNSView(context _: Context) -> EditorFindBarWindowProbeView {
        let view = EditorFindBarWindowProbeView()
        view.bridge = bridge
        return view
    }

    func updateNSView(_ nsView: EditorFindBarWindowProbeView, context _: Context) {
        nsView.bridge = bridge
        // Safe from inside a view update only because `attach` defers the publish.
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
