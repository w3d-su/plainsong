import AppKit
import QuartzCore
import SwiftUI

/// The animated ASCII Frost scene layer. It is deliberately a background, not an
/// overlay: content remains opaque or translucent on its own terms and the editor
/// is never wrapped in a per-frame SwiftUI update.
struct ASCIIFrostBackdrop: NSViewRepresentable {
    let animationsEnabled: Bool

    func makeNSView(context _: Context) -> ASCIIFrostBackdropView {
        ASCIIFrostBackdropView(animationsEnabled: animationsEnabled)
    }

    func updateNSView(_ view: ASCIIFrostBackdropView, context _: Context) {
        view.animationsEnabled = animationsEnabled
    }

    static func dismantleNSView(_ view: ASCIIFrostBackdropView, coordinator _: ()) {
        view.stopObserving()
    }
}

@MainActor
final class ASCIIFrostBackdropView: NSView {
    var animationsEnabled: Bool {
        didSet {
            guard animationsEnabled != oldValue else { return }
            refreshEnvironment()
        }
    }

    private let material = NSVisualEffectView()
    private let overlay = ASCIIFrostBackdropOverlay()
    private let globalObservers = ASCIIFrostNotificationBag()
    private let windowObservers = ASCIIFrostNotificationBag()

    init(animationsEnabled: Bool) {
        self.animationsEnabled = animationsEnabled
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true

        material.material = .underWindowBackground
        material.blendingMode = .behindWindow
        material.state = .followsWindowActiveState
        material.autoresizingMask = [.width, .height]
        addSubview(material)

        overlay.autoresizingMask = [.width, .height]
        addSubview(overlay)

        installGlobalObservers()
        refreshEnvironment()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        nil
    }

    override var isOpaque: Bool {
        false
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        material.frame = bounds
        overlay.frame = bounds
        refreshEnvironment()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshEnvironment()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshEnvironment()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installWindowObservers()
        refreshEnvironment()
    }

    func stopObserving() {
        globalObservers.removeAll()
        windowObservers.removeAll()
    }

    private func installGlobalObservers() {
        guard globalObservers.isEmpty else { return }

        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            Notification.Name("NSProcessInfoPowerStateDidChangeNotification"),
        ]
        for name in names {
            globalObservers.add(center.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshEnvironment()
                }
            })
        }

        globalObservers.add(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshEnvironment()
                }
            },
            from: NSWorkspace.shared.notificationCenter
        )
    }

    private func installWindowObservers() {
        windowObservers.removeAll()
        guard let window else { return }

        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeBackingPropertiesNotification,
        ]
        for name in names {
            windowObservers.add(center.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshEnvironment()
                }
            })
        }
    }

    private func refreshEnvironment() {
        guard let window else {
            overlay.update(
                appearance: effectiveAppearance,
                scaleFactor: NSScreen.main?.backingScaleFactor ?? 2,
                policy: currentPolicy(windowVisible: false)
            )
            return
        }

        let policy = currentPolicy(
            windowVisible: !window.isMiniaturized
                && window.occlusionState.contains(.visible)
        )
        overlay.update(
            appearance: effectiveAppearance,
            scaleFactor: window.backingScaleFactor,
            policy: policy
        )
    }

    private func currentPolicy(windowVisible: Bool) -> ASCIIFrostMotionPolicy {
        ASCIIFrostMotionPolicy(
            userEnabled: animationsEnabled,
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            applicationActive: NSApplication.shared.isActive,
            windowVisible: windowVisible
        )
    }
}

/// NotificationCenter tokens are not Sendable, while deinit is nonisolated. The
/// bag owns the removal and lets the backdrop's deinit stay out of MainActor state.
final class ASCIIFrostNotificationBag: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(center: NotificationCenter, token: NSObjectProtocol)] = []

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.isEmpty
    }

    func add(_ token: NSObjectProtocol) {
        add(token, from: .default)
    }

    func add(_ token: NSObjectProtocol, from center: NotificationCenter) {
        lock.lock()
        defer { lock.unlock() }
        entries.append((center, token))
    }

    func removeAll() {
        lock.lock()
        let removed = entries
        entries.removeAll()
        lock.unlock()
        for entry in removed {
            entry.center.removeObserver(entry.token)
        }
    }

    deinit {
        removeAll()
    }
}
