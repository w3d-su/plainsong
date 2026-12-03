import AppKit
import Combine
import SwiftUI

/// The environment inputs that decide whether Frost may move. Accessibility values
/// remain available to the stylesheet too; the native-only vetoes are the ones a
/// `prefers-*` media query cannot observe.
struct ASCIIFrostMotionEnvironment: Equatable {
    var reduceMotion = false
    var reduceTransparency = false
    var increaseContrast = false
    var lowPowerMode = false
    var applicationActive = true
    var windowVisible = true

    static func current(window: NSWindow?) -> ASCIIFrostMotionEnvironment {
        ASCIIFrostMotionEnvironment(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            applicationActive: NSApplication.shared.isActive,
            windowVisible: window.map {
                !$0.isMiniaturized && $0.occlusionState.contains(.visible)
            } ?? true
        )
    }

    var pausesPreviewMotion: Bool {
        lowPowerMode || !applicationActive || !windowVisible
    }

    func policy(userEnabled: Bool) -> ASCIIFrostMotionPolicy {
        ASCIIFrostMotionPolicy(
            userEnabled: userEnabled,
            reduceMotion: reduceMotion,
            reduceTransparency: reduceTransparency,
            increaseContrast: increaseContrast,
            lowPowerMode: lowPowerMode,
            applicationActive: applicationActive,
            windowVisible: windowVisible
        )
    }
}

private struct ASCIIFrostMotionEnvironmentKey: EnvironmentKey {
    static let defaultValue = ASCIIFrostMotionEnvironment()
}

extension EnvironmentValues {
    var asciiFrostMotionEnvironment: ASCIIFrostMotionEnvironment {
        get { self[ASCIIFrostMotionEnvironmentKey.self] }
        set { self[ASCIIFrostMotionEnvironmentKey.self] = newValue }
    }
}

/// One observation point per scene. The Settings preview card and the WebKit preview
/// both need the same Low Power, active, and occlusion state as the native backdrop.
@MainActor
final class ASCIIFrostMotionObserver: ObservableObject {
    @Published private(set) var environment: ASCIIFrostMotionEnvironment

    private weak var window: NSWindow?
    private let globalObservers = ASCIIFrostNotificationBag()
    private let windowObservers = ASCIIFrostNotificationBag()

    init() {
        environment = .current(window: nil)
        installGlobalObservers()
    }

    func attach(to window: NSWindow?) {
        guard self.window !== window else {
            scheduleRefresh()
            return
        }

        windowObservers.removeAll()
        self.window = window
        installWindowObservers()
        scheduleRefresh()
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
                    self?.refresh()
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
                    self?.refresh()
                }
            },
            from: NSWorkspace.shared.notificationCenter
        )
    }

    private func installWindowObservers() {
        guard let window else { return }

        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification,
        ]
        for name in names {
            let detaches = name == NSWindow.willCloseNotification
            windowObservers.add(center.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    if detaches {
                        self?.attach(to: nil)
                    } else {
                        self?.refresh()
                    }
                }
            })
        }
    }

    private func refresh() {
        let next = ASCIIFrostMotionEnvironment.current(window: window)
        guard next != environment else { return }
        environment = next
    }

    private func scheduleRefresh() {
        Task { @MainActor [weak self] in
            self?.refresh()
        }
    }
}

struct ASCIIFrostMotionWindowProbe: NSViewRepresentable {
    let observer: ASCIIFrostMotionObserver

    func makeNSView(context _: Context) -> ProbeView {
        let view = ProbeView()
        view.observer = observer
        return view
    }

    func updateNSView(_ view: ProbeView, context _: Context) {
        view.observer = observer
        view.attach()
    }

    @MainActor
    final class ProbeView: NSView {
        weak var observer: ASCIIFrostMotionObserver?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach()
        }

        override func hitTest(_: NSPoint) -> NSView? {
            nil
        }

        func attach() {
            observer?.attach(to: window)
        }
    }
}
