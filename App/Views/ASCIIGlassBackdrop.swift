import AppKit
import SwiftUI

/// The ASCII Glass theme's window backdrop: the desktop through frosted glass with the
/// animated ASCII artwork over it (`ASCIIGlassArtwork`). Decorative only: it never takes
/// clicks and is hidden from accessibility.
struct ASCIIGlassBackdrop: NSViewRepresentable {
    var prefersAnimation: Bool

    func makeNSView(context _: Context) -> ASCIIGlassBackdropView {
        let view = ASCIIGlassBackdropView()
        view.prefersAnimation = prefersAnimation
        return view
    }

    func updateNSView(_ view: ASCIIGlassBackdropView, context _: Context) {
        view.prefersAnimation = prefersAnimation
    }
}

/// When the backdrop moves. Reduce Motion, Low Power Mode, and a hidden (occluded or
/// miniaturized) window each hold it on a still frame, and the user can hold it from
/// Settings. A frozen ripple still shows a varied field, so a held backdrop is a still
/// image rather than a blank.
struct ASCIIGlassMotionPolicy: Equatable {
    var prefersAnimation = true
    var reduceMotion = false
    var lowPowerMode = false
    var isWindowVisible = false

    var animates: Bool {
        prefersAnimation && !reduceMotion && !lowPowerMode && isWindowVisible
    }
}

/// The system settings the backdrop follows. Tests replace the reader.
struct ASCIIGlassSystemSettings: Equatable {
    var reduceMotion: Bool
    var lowPowerMode: Bool
    var increaseContrast: Bool

    @MainActor
    static func current() -> ASCIIGlassSystemSettings {
        ASCIIGlassSystemSettings(
            reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            increaseContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        )
    }
}


@MainActor
final class ASCIIGlassBackdropView: NSView {
    var prefersAnimation = true {
        didSet {
            guard prefersAnimation != oldValue else { return }
            updateMotion()
        }
    }

    var readSystemSettings: @MainActor () -> ASCIIGlassSystemSettings = { ASCIIGlassSystemSettings.current() } {
        didSet { refreshSystemSettings() }
    }

    let artwork = ASCIIGlassArtwork()
    private let glass = NSVisualEffectView()
    private let artworkHost = NSView()
    private(set) var motionPolicy = ASCIIGlassMotionPolicy()
    private var systemSettings = ASCIIGlassSystemSettings(reduceMotion: false, lowPowerMode: false, increaseContrast: false)
    private var systemObservers: [ASCIIGlassNotificationToken] = []
    private var windowObservers: [ASCIIGlassNotificationToken] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        glass.material = .underWindowBackground
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.autoresizingMask = [.width, .height]
        glass.frame = bounds
        addSubview(glass)

        // Layer-hosting: AppKit leaves the artwork's sublayers alone.
        artworkHost.layer = artwork.root
        artworkHost.wantsLayer = true
        artworkHost.autoresizingMask = [.width, .height]
        artworkHost.frame = bounds
        addSubview(artworkHost)

        artwork.pause()
        observeSystemSettings()
        refreshSystemSettings()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var isAnimating: Bool {
        !artwork.isPaused
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func isAccessibilityElement() -> Bool {
        false
    }

    override func accessibilityChildren() -> [Any]? {
        []
    }

    override func layout() {
        super.layout()
        artwork.layout(bounds: artworkHost.bounds, scale: window?.backingScaleFactor ?? 2)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers = window.map { window in
            let names: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
                NSApplication.didHideNotification,
                NSApplication.didUnhideNotification,
            ]
            return names.map { name in
                ASCIIGlassNotificationToken(center: .default, name: name) { [weak self] in
                    self?.updateMotion()
                }
            }
        } ?? []
        needsLayout = true
        updateMotion()
    }

    private func observeSystemSettings() {
        systemObservers = [
            ASCIIGlassNotificationToken(
                center: NSWorkspace.shared.notificationCenter,
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
            ) { [weak self] in
                self?.refreshSystemSettings()
            },
            ASCIIGlassNotificationToken(
                center: .default,
                name: .NSProcessInfoPowerStateDidChange
            ) { [weak self] in
                self?.refreshSystemSettings()
            },
        ]
    }

    func refreshSystemSettings() {
        systemSettings = readSystemSettings()
        applyAppearance()
        updateMotion()
    }

    private func applyAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        artwork.apply(dark: isDark, increaseContrast: systemSettings.increaseContrast)
    }

    func updateMotion() {
        // `isVisible` rather than occlusionState: the render server already throttles
        // compositing for covered windows, and occlusionState never reports `.visible`
        // at all on macOS 27 betas, which would freeze the field permanently.
        motionPolicy = ASCIIGlassMotionPolicy(
            prefersAnimation: prefersAnimation,
            reduceMotion: systemSettings.reduceMotion,
            lowPowerMode: systemSettings.lowPowerMode,
            isWindowVisible: window?.isVisible == true
        )
        if motionPolicy.animates {
            artwork.resume()
        } else {
            artwork.pause()
        }
    }
}

/// Removes its observer when released. `isolated deinit` needs Swift 6.2 and CI still
/// builds with Xcode 16.4, so the view holds these instead of removing observers in
/// `deinit`.
final class ASCIIGlassNotificationToken: @unchecked Sendable {
    private let center: NotificationCenter
    private let observer: NSObjectProtocol

    @MainActor
    init(
        center: NotificationCenter,
        name: Notification.Name,
        object: AnyObject? = nil,
        onChange: @escaping @MainActor () -> Void
    ) {
        self.center = center
        // Delivered on the main queue: the power-state notification can be posted elsewhere.
        observer = center.addObserver(forName: name, object: object, queue: .main) { _ in
            MainActor.assumeIsolated { onChange() }
        }
    }

    deinit {
        center.removeObserver(observer)
    }
}

/// A frosted card behind the preview pane: the window's own contents — glass, tint and
/// the moving glyphs — blurred again with a hairline rim, so rendered prose reads clearly
/// while the artwork keeps glowing through as soft color.
struct ASCIIGlassPaneCard: NSViewRepresentable {
    var cornerRadius: CGFloat = 12

    func makeNSView(context _: Context) -> ASCIIGlassPaneCardView {
        ASCIIGlassPaneCardView(cornerRadius: cornerRadius)
    }

    func updateNSView(_: ASCIIGlassPaneCardView, context _: Context) {}
}

@MainActor
final class ASCIIGlassPaneCardView: NSVisualEffectView {
    private let cornerRadius: CGFloat

    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        super.init(frame: .zero)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        maskImage = Self.roundedMask(radius: cornerRadius)
        updateRim()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    override func isAccessibilityElement() -> Bool {
        false
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateRim()
    }

    private func updateRim() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.cornerRadius = cornerRadius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        layer?.borderColor = (isDark
            ? NSColor.white.withAlphaComponent(0.14)
            : NSColor.white.withAlphaComponent(0.65)).cgColor
    }

    private static func roundedMask(radius: CGFloat) -> NSImage {
        let edge = radius * 2 + 1
        let image = NSImage(size: NSSize(width: edge, height: edge), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        image.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        image.resizingMode = .stretch
        return image
    }
}
