import AppKit
import Combine
import EditorKit
import SwiftUI

@MainActor
final class AppKitFocusCoordinator {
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
                try? await Task.sleep(nanoseconds: delay)
                if Task.isCancelled { break }
                cont.yield(())
                if delay < 50_000_000 { delay = min(50_000_000, delay &* 2) }
            }
            cont.finish()
        }
        defer { NotificationCenter.default.removeObserver(obs); cont.finish(); timer.cancel() }
        await Task.yield()
        if Task.isCancelled || attempt() == .done { return }
        for await _ in wakes where Task.isCancelled || attempt() == .done
            || DispatchTime.now().uptimeNanoseconds >= deadline
        {
            return
        }
    }
}

final class WindowKeyObserver: @unchecked Sendable {
    private let tokens: [NSObjectProtocol]

    @MainActor
    init(
        window: NSWindow? = nil, synchronousMainThread: Bool = false,
        onChange: @escaping @MainActor @Sendable () -> Void
    ) {
        let queue: OperationQueue? = synchronousMainThread ? nil : .main
        tokens = [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: queue) { _ in
                if synchronousMainThread, Thread.isMainThread {
                    MainActor.assumeIsolated { onChange() }
                } else { Task { @MainActor in onChange() } }
            }
        }
    }

    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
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

struct WindowAttachmentProbe: NSViewRepresentable {
    let notifiesOnLayout: Bool; let onUpdate, onWindowChange: (NSWindow?) -> Void

    func makeNSView(context _: Context) -> WindowAttachmentProbeView {
        let view = WindowAttachmentProbeView()
        view.notifiesOnLayout = notifiesOnLayout; view.onWindowChange = onWindowChange; return view
    }

    func updateNSView(_ view: WindowAttachmentProbeView, context _: Context) {
        view.notifiesOnLayout = notifiesOnLayout; view.onWindowChange = onWindowChange; onUpdate(view.window)
    }
}

@MainActor
final class EditorFindBarWindowBridge: ObservableObject {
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

@MainActor
final class WindowKeyStateTracker: ObservableObject {
    @Published private(set) var keyEpoch: UInt64 = 0
    @Published private(set) var searchFieldMountEpoch: UInt64 = 0
    private(set) weak var window: NSWindow?; private(set) weak var boundSearchField: NSTextField?
    private var keyObservation: WindowKeyObserver?
    var isKeyWindow: Bool {
        window?.isKeyWindow == true
    }

    func attach(to window: NSWindow?) {
        guard self.window !== window else { refreshBoundSearchFieldIfNeeded(); return }
        keyObservation = nil; self.window = window; boundSearchField = nil
        if let window {
            keyObservation = WindowKeyObserver(window: window) { [weak self] in self?.keyEpoch &+= 1 }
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
    var containsMarkdownEditor: Bool {
        contentView?.firstSubview { $0.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier } != nil
    }

    var isMarkdownEditorFirstResponder: Bool {
        (firstResponder as? NSView).map {
            sequence(first: $0, next: \.superview)
                .contains { $0.accessibilityIdentifier() == EditorAccessibility.textViewIdentifier }
        } ?? false
    }
}
