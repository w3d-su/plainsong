import AppKit
import Combine
import EditorKit
import MarkdownCore
import SwiftUI

struct EditorFindBar: View {
    @EnvironmentObject private var appState: AppState
    @FocusState private var chromeFocus: EditorFindChromeFocus?
    @StateObject private var windowBridge = EditorFindBarWindowBridge()

    var body: some View {
        let app = appState, ui = app.editorFindHost.ui, acc = EditorFindAccessibility.self
        let queryB = Binding(get: { app.editorFindHost.ui.queryText }, set: { app.handleEditorFindQueryTextChange($0) })
        let caseB = Binding(get: { app.editorFindHost.ui.matchCase }, set: { app.setEditorFindMatchCase($0) })
        let wordB = Binding(
            get: { app.editorFindHost.ui.wholeWord },
            set: { app.updateEditorFindOption(\.wholeWord, to: $0) }
        )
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
                    text: queryB, focusRequestID: ui.focusRequestID, isEnabled: true,
                    readFocusSnapshot: { app.editorFindHost.ui.focusSnapshot },
                    markFocusApplied: { app.markEditorFindFocusApplied($0) },
                    markSelectAllApplied: { app.markEditorFindSelectAllApplied($0) },
                    onSubmit: { app.stepEditorFindFromBarControl(.next) }, onEscape: { app.closeEditorFindBar() },
                    onReplaceOwnerMount: { app.trackReplaceMarkedTextOwner($0, mounted: true) },
                    onReplaceOwnerUnmount: { app.trackReplaceMarkedTextOwner($0, mounted: false) }
                ).frame(minWidth: 160, idealWidth: 220, maxWidth: 320).frame(height: 24)
                Toggle(isOn: caseB) { Text("Aa").font(.caption.weight(.semibold)) }
                    .toggleStyle(.button).focused($chromeFocus, equals: .matchCase)
                    .accessibilityIdentifier(acc.matchCase).accessibilityLabel("Match case")
                Toggle(isOn: wordB) { Image(systemName: "text.word.spacing") }
                    .toggleStyle(.button).focused($chromeFocus, equals: .wholeWord)
                    .accessibilityIdentifier(acc.wholeWord).accessibilityLabel("Whole word")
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
        }.padding(.horizontal, 12).padding(.vertical, 6).background(.bar)
            .accessibilityElement(children: .contain).accessibilityIdentifier(acc.bar)
            .onExitCommand { app.closeEditorFindBarFromExitCommand() }
            .background(EditorFindBarWindowReader(bridge: windowBridge))
            .onChange(of: chromeFocus) { _, focus in
                app.setEditorFindChromeFocus(focus, inWindowNumber: windowBridge.windowNumber)
            }
            .onChange(of: windowBridge.windowNumber) { previous, number in
                guard chromeFocus != nil else { return }
                app.setEditorFindChromeFocus(nil, inWindowNumber: previous)
                app.setEditorFindChromeFocus(chromeFocus, inWindowNumber: number)
            }
            .onDisappear {
                let win = windowBridge.windowNumber ?? windowBridge.lastAttachedWindowNumber
                app.setEditorFindChromeFocus(nil, inWindowNumber: win)
            }
    }
}

struct EditorReplaceRowModel: Equatable {
    let replacementText: String; let replacementValidity: EditorReplaceValueValidity
    let hasActiveQuery, isTruncated: Bool; let activity: EditorReplaceActivity; let status: EditorReplaceStatus?

    @MainActor init(appState: AppState) {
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
        let replB = Binding(
            get: { app.editorFindHost.ui.replacementText },
            set: { app.handleEditorReplaceTextChange($0) }
        )
        let sym: (String)
            -> AnyView = { AnyView(Image(systemName: $0).foregroundStyle(.secondary).accessibilityHidden(true)) }
        HStack(spacing: 8) {
            sym("arrow.left.arrow.right")
            EditorReplaceField(
                text: replB, errorText: fieldError, onSubmit: { app.replaceFromEditorReplaceBar(in: $0) },
                onEscape: { app.closeEditorFindBar() },
                onOwnerMount: { app.trackReplaceMarkedTextOwner($0, mounted: true) },
                onOwnerUnmount: { app.trackReplaceMarkedTextOwner($0, mounted: false) },
                onRemovalWhileFocused: handOff(acc.replacementField)
            ).frame(minWidth: 160, idealWidth: 220, maxWidth: 320).frame(height: 24)
            if let fieldError {
                sym("exclamationmark.circle"); EditorFindBarLabel(
                    text: fieldError,
                    identifier: acc.replacementFieldError
                )
            }
            EditorFindBarButton(title: "Replace", identifier: acc.replaceButton,
                                accessibilityHelp: "Replaces the current match and moves to the next",
                                isEnabled: !disabled, onRemovalWhileFocused: handOff(acc.replaceButton),
                                onEscape: escape) { app.replaceFromEditorReplaceBar(in: $0) }.fixedSize()
            EditorFindBarButton(title: "Replace All", identifier: acc.replaceAllButton,
                                accessibilityHelp: "Replaces every match in this document as one undo step",
                                isEnabled: !disabled, onRemovalWhileFocused: handOff(acc.replaceAllButton),
                                onEscape: escape) { app.replaceAllFromEditorReplaceBar(in: $0) }.fixedSize()
            if let text = EditorReplaceStatusText.progress(model.activity) {
                sym(model.activity == .applying ? "hourglass" : "clock.arrow.circlepath")
                EditorFindBarLabel(text: text, identifier: acc.replaceProgress, isSecondary: true)
                if case .preparing = model.activity {
                    EditorFindBarButton(
                        title: "Cancel",
                        identifier: acc.replaceCancelButton,
                        accessibilityLabel: "Cancel Replace All",
                        onRemovalWhileFocused: handOff(acc.replaceCancelButton),
                        onEscape: escape
                    ) { _ in
                        if app.editorFindHost.replaceBatch.isPreparing { app.cancelEditorReplaceAll() }
                    }.fixedSize()
                }
            } else if let status = model.status, status.kind != .overflow {
                sym(status.kind == .blocked ? (status.isTransient ? "clock" : "lock")
                    : status.kind == .result ? "checkmark.circle" : "info.circle")
                let statusID = status.kind == .blocked ? acc.replaceBlockedReason : acc.replaceStatus
                EditorFindBarLabel(text: status.text, identifier: statusID)
            }
            if model.hasActiveQuery, model.isTruncated || model.status?.kind == .overflow {
                sym("exclamationmark.triangle")
                EditorFindBarLabel(text: EditorReplaceStatusText.overflow, identifier: acc.replaceOverflow)
            }
            Spacer(minLength: 0)
        }.accessibilityElement(children: .contain).accessibilityIdentifier(acc.replaceRow)
    }
}

@MainActor final class AppKitFocusCoordinator {
    enum AttemptOutcome { case done, retry }

    static func settle(
        timeoutNanoseconds: UInt64 = 3_000_000_000, pollFallbackNanoseconds: UInt64 = 16_000_000,
        observeWindow: NSWindow? = nil, attempt: @escaping @MainActor () -> AttemptOutcome
    ) async {
        if Task.isCancelled || attempt() == .done { return }
        let deadline = DispatchTime.now().uptimeNanoseconds &+ timeoutNanoseconds
        let (wakes, cont) = AsyncStream.makeStream(of: Void.self)
        let obs = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: observeWindow, queue: .main
        ) { _ in cont.yield(()) }
        let timer = Task { @MainActor in
            var delay = pollFallbackNanoseconds
            while !Task.isCancelled, DispatchTime.now().uptimeNanoseconds < deadline {
                try? await Task.sleep(nanoseconds: delay); if Task.isCancelled { break }; cont.yield(())
                if delay < 50_000_000 { delay = min(50_000_000, delay &* 2) }
            }
            cont.finish()
        }
        defer { NotificationCenter.default.removeObserver(obs); cont.finish(); timer.cancel() }
        await Task.yield(); if Task.isCancelled || attempt() == .done { return }
        for await _ in wakes where Task.isCancelled || attempt() == .done
            || DispatchTime.now().uptimeNanoseconds >= deadline
        {
            return
        }
    }
}

class WindowAttachmentProbeView: NSView {
    var onWindowChange: ((NSWindow?) -> Void)?; var notifiesOnLayout = false
    override var intrinsicContentSize: NSSize {
        .zero
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow(); notifyWindow()
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview(); notifyWindow()
    }

    override func layout() {
        super.layout(); if notifiesOnLayout { notifyWindow() }
    }

    func notifyWindow() {
        onWindowChange?(window)
    }
}

@MainActor final class EditorFindBarWindowBridge: ObservableObject {
    @Published private(set) var windowNumber: Int?
    private(set) var lastAttachedWindowNumber: Int?
    private var desiredWindowNumber: Int?, generation: UInt64 = 0, publishTask: Task<Void, Never>?

    func attach(to window: NSWindow?) {
        let number = window?.windowNumber; guard desiredWindowNumber != number else { return }
        desiredWindowNumber = number; generation &+= 1; let scheduled = generation; publishTask?.cancel()
        publishTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, scheduled == generation else { return }
            publishTask = nil; guard windowNumber != number else { return }
            windowNumber = number; if let number { lastAttachedWindowNumber = number }
        }
    }
}

final class EditorFindBarWindowProbeView: WindowAttachmentProbeView {
    weak var bridge: EditorFindBarWindowBridge?
    override func notifyWindow() {
        bridge?.attach(to: window)
    }
}

struct EditorFindBarWindowReader: NSViewRepresentable {
    @ObservedObject var bridge: EditorFindBarWindowBridge
    func makeNSView(context _: Context) -> EditorFindBarWindowProbeView {
        let view = EditorFindBarWindowProbeView(); view.bridge = bridge; return view
    }

    func updateNSView(_ nsView: EditorFindBarWindowProbeView, context _: Context) {
        nsView.bridge = bridge; bridge.attach(to: nsView.window)
    }

    static func dismantleNSView(_ nsView: EditorFindBarWindowProbeView, coordinator _: ()) {
        nsView.bridge?.attach(to: nil); nsView.bridge = nil
    }
}

@MainActor final class WindowKeyStateTracker: ObservableObject {
    @Published private(set) var keyEpoch: UInt64 = 0
    @Published private(set) var searchFieldMountEpoch: UInt64 = 0
    private(set) weak var window: NSWindow?; private(set) weak var boundSearchField: NSTextField?
    private nonisolated(unsafe) var keyTokens: [NSObjectProtocol] = []
    var isKeyWindow: Bool {
        window?.isKeyWindow == true
    }

    deinit { keyTokens.forEach(NotificationCenter.default.removeObserver) }

    func attach(to window: NSWindow?) {
        guard self.window !== window else { refreshBoundSearchFieldIfNeeded(); return }
        keyTokens.forEach(NotificationCenter.default.removeObserver); keyTokens = []
        self.window = window; boundSearchField = nil
        if let window {
            keyTokens = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.keyEpoch &+= 1 }
                }
            }
            refreshBoundSearchFieldIfNeeded()
        }
        Task { @MainActor [weak self] in self?.keyEpoch &+= 1 }
    }

    func bindSearchField(_ field: NSTextField) {
        let id = WorkspaceSearchFieldFocus.accessibilityIdentifier
        if field.accessibilityIdentifier() != id { field.setAccessibilityIdentifier(id) }
        guard WorkspaceSearchFieldFocus.matchesSearchField(field), boundSearchField !== field else { return }
        boundSearchField = field; Task { @MainActor [weak self] in self?.searchFieldMountEpoch &+= 1 }
    }

    func resolvedSearchField() -> NSTextField? {
        if let field = boundSearchField, field.window != nil,
           WorkspaceSearchFieldFocus.matchesSearchField(field) { return field }
        return WorkspaceSearchFieldFocus.findSearchTextField(in: window?.contentView)
    }

    func refreshBoundSearchFieldIfNeeded() {
        if let field = boundSearchField, field.window != nil,
           WorkspaceSearchFieldFocus.matchesSearchField(field) { return }
        boundSearchField = nil
        if let found = WorkspaceSearchFieldFocus.findSearchTextField(in: window?.contentView) { bindSearchField(found) }
    }
}

extension NSView {
    func firstSubview(matching predicate: (NSView) -> Bool) -> NSView? {
        if predicate(self) { return self }
        for sub in subviews {
            if let found = sub.firstSubview(matching: predicate) { return found }
        }
        return nil
    }
}

extension NSWindow {
    var isMarkdownEditorFirstResponder: Bool {
        (firstResponder as? NSView).map {
            sequence(first: $0, next: \.superview)
                .contains { $0.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier }
        } ?? false
    }
}
