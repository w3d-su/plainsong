import AppKit
@testable import Plainsong
import SwiftUI
@preconcurrency import WebKit
import XCTest

@MainActor
final class ThemeVisualSnapshotTests: XCTestCase {
    private static let captureEnvKeys = [
        "TEST_RUNNER_PLAINSONG_VISUAL_CAPTURE_DIR",
        "PLAINSONG_VISUAL_CAPTURE_DIR",
    ]

    func testCaptureThemeVisualSnapshots() async throws {
        guard let requestedDirectory = Self.requestedOutputDirectory() else { return }
        let outputDirectory = try Self.prepareWritableOutputDirectory(requested: requestedDirectory)
        let workspace = try ThemeVisualCaptureSupport.makeSampleWorkspace(bundle: Bundle(for: Self.self))
        defer { try? FileManager.default.removeItem(at: workspace.rootURL.deletingLastPathComponent()) }

        let suiteName = "app.plainsong.visual-snapshot.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        try await captureWorkspaceShot(
            theme: .standard,
            backdropTime: nil,
            workspace: workspace,
            userDefaults: defaults,
            outputURL: outputDirectory.appendingPathComponent("01-default-workspace.png")
        )
        try await captureWorkspaceShot(
            theme: .asciiFrostDark,
            backdropTime: 0.0,
            workspace: workspace,
            userDefaults: defaults,
            outputURL: outputDirectory.appendingPathComponent("02-ascii-frost-dark-t0.png")
        )
        try await captureWorkspaceShot(
            theme: .asciiFrostDark,
            backdropTime: 2.4,
            workspace: workspace,
            userDefaults: defaults,
            outputURL: outputDirectory.appendingPathComponent("03-ascii-frost-dark-t1.png")
        )
        try await captureWorkspaceShot(
            theme: .asciiFrostLight,
            backdropTime: 1.2,
            workspace: workspace,
            userDefaults: defaults,
            outputURL: outputDirectory.appendingPathComponent("04-ascii-frost-light.png")
        )
        try await captureEmptyStateShot(
            theme: .asciiFrostDark,
            backdropTime: 1.6,
            sampleFiles: workspace.recentURLs,
            userDefaults: defaults,
            outputURL: outputDirectory.appendingPathComponent("05-ascii-frost-empty-state.png")
        )
        try await captureSettingsThemesShot(
            theme: .asciiFrostDark,
            userDefaults: defaults,
            outputURL: outputDirectory.appendingPathComponent("06-settings-themes.png")
        )
    }

    private func captureWorkspaceShot(
        theme: AppThemeID,
        backdropTime: TimeInterval?,
        workspace: ThemeVisualSampleWorkspace,
        userDefaults: UserDefaults,
        outputURL: URL
    ) async throws {
        let appState = AppState(shouldRestoreLastOpenedFile: false, userDefaults: userDefaults)
        appState.preferences.setAppTheme(theme)
        appState.preferences.setThemeAnimationsEnabled(true)
        appState.setLayoutMode(.sourcePreview)
        try appState.openWorkspace(url: workspace.rootURL, rememberAsLastOpened: false)
        appState.openWorkspaceFile(workspace.primaryDocumentURL)

        var inspectorIntent = true
        var inspectorWidth = InspectorLayout.defaultWidth
        let rootView = WorkspaceWindow(
            inspectorIntentOverride: Binding(get: { inspectorIntent }, set: { inspectorIntent = $0 }),
            inspectorWidthOverride: Binding(get: { inspectorWidth }, set: { inspectorWidth = $0 })
        )
        .environmentObject(appState)
        .environment(\.asciiBackdropOverrideTime, backdropTime)

        let definition = AppThemeRegistry.definition(for: theme)
        let window = ThemeVisualCaptureSupport.makeWindow(
            size: NSSize(width: 1280, height: 800),
            rootView: rootView,
            appearanceName: definition.preferredNSAppearanceName,
            usesFrostedChrome: definition.usesFrostedWindowChrome
        )
        defer { window.close() }

        let expectedTheme = appState.preferences.effectivePreviewThemeIdentifier
        await ThemeVisualCaptureSupport.settleWindowAndWebViews(window, expectedPreviewTheme: expectedTheme)
        let pngData = try await ThemeVisualCaptureSupport.renderCompositePNG(of: window)
        try pngData.write(to: outputURL, options: .atomic)
    }

    private func captureEmptyStateShot(
        theme: AppThemeID,
        backdropTime: TimeInterval?,
        sampleFiles: [URL],
        userDefaults: UserDefaults,
        outputURL: URL
    ) async throws {
        let appState = AppState(shouldRestoreLastOpenedFile: false, userDefaults: userDefaults)
        appState.preferences.setAppTheme(theme)
        appState.preferences.setThemeAnimationsEnabled(true)
        appState.recentItemURLs = sampleFiles

        var inspectorIntent = false
        var inspectorWidth = InspectorLayout.defaultWidth
        let rootView = WorkspaceWindow(
            inspectorIntentOverride: Binding(get: { inspectorIntent }, set: { inspectorIntent = $0 }),
            inspectorWidthOverride: Binding(get: { inspectorWidth }, set: { inspectorWidth = $0 })
        )
        .environmentObject(appState)
        .environment(\.asciiBackdropOverrideTime, backdropTime)

        let definition = AppThemeRegistry.definition(for: theme)
        let window = ThemeVisualCaptureSupport.makeWindow(
            size: NSSize(width: 1280, height: 800),
            rootView: rootView,
            appearanceName: definition.preferredNSAppearanceName,
            usesFrostedChrome: definition.usesFrostedWindowChrome
        )
        defer { window.close() }

        await ThemeVisualCaptureSupport.settleWindow(window, durationMilliseconds: 450)
        let pngData = try await ThemeVisualCaptureSupport.renderCompositePNG(of: window)
        try pngData.write(to: outputURL, options: .atomic)
    }

    private func captureSettingsThemesShot(
        theme: AppThemeID,
        userDefaults: UserDefaults,
        outputURL: URL
    ) async throws {
        let appState = AppState(shouldRestoreLastOpenedFile: false, userDefaults: userDefaults)
        appState.preferences.setAppTheme(theme)
        appState.preferences.setThemeAnimationsEnabled(true)

        let definition = AppThemeRegistry.definition(for: theme)
        let rootView = SettingsView(initialTab: .themes)
            .environmentObject(appState)
            .preferredColorScheme(definition.preferredColorScheme)
            .tint(definition.id.isASCIIFrostFamily ? Color(hexRGB: 0x0D9488) : .accentColor)

        let window = ThemeVisualCaptureSupport.makeWindow(
            size: NSSize(width: 520, height: 560),
            rootView: rootView,
            appearanceName: definition.preferredNSAppearanceName,
            usesFrostedChrome: false
        )
        window.title = "Themes"
        defer { window.close() }

        await ThemeVisualCaptureSupport.settleWindow(window, durationMilliseconds: 450)
        let pngData = try await ThemeVisualCaptureSupport.renderCompositePNG(of: window)
        try pngData.write(to: outputURL, options: .atomic)
    }

    private static func requestedOutputDirectory() -> URL? {
        let env = ProcessInfo.processInfo.environment
        for key in captureEnvKeys {
            if let value = env[key], !value.isEmpty {
                return URL(fileURLWithPath: value, isDirectory: true)
            }
        }
        return nil
    }

    /// Uses the requested directory when writable inside the app sandbox; otherwise falls back
    /// to a deterministic folder inside the app container's temporary directory.
    private static func prepareWritableOutputDirectory(requested: URL) throws -> URL {
        do {
            try FileManager.default.createDirectory(at: requested, withIntermediateDirectories: true)
            let probe = requested.appendingPathComponent(".write-probe")
            try Data().write(to: probe, options: .atomic)
            try? FileManager.default.removeItem(at: probe)
            return requested
        } catch {
            let fallback = FileManager.default.temporaryDirectory
                .appendingPathComponent("plainsong-visual-snapshots", isDirectory: true)
            try FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
            NSLog("[ThemeVisualSnapshotTests] Fallback output directory: %@", fallback.path)
            return fallback
        }
    }
}

private struct ThemeVisualSampleWorkspace {
    let rootURL: URL
    let primaryDocumentURL: URL
    let recentURLs: [URL]
}

@MainActor
private enum ThemeVisualCaptureSupport {
    static func makeWindow(
        size: NSSize,
        rootView: some View,
        appearanceName: NSAppearance.Name?,
        usesFrostedChrome: Bool
    ) -> NSWindow {
        var styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        if usesFrostedChrome {
            styleMask.insert(.fullSizeContentView)
        }
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: 80, y: 80), size: size),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = appearanceName.flatMap(NSAppearance.init(named:))
        window.titlebarAppearsTransparent = usesFrostedChrome
        window.isOpaque = true
        if usesFrostedChrome {
            let isDark = appearanceName == .darkAqua
            window.backgroundColor = isDark
                ? NSColor(srgbRed: 0x07 / 255.0, green: 0x0C / 255.0, blue: 0x12 / 255.0, alpha: 1.0)
                : NSColor(srgbRed: 0xEE / 255.0, green: 0xF7 / 255.0, blue: 0xFB / 255.0, alpha: 1.0)
        } else {
            window.backgroundColor = .windowBackgroundColor
        }

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: size)
        window.contentView = hostingView
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.layoutIfNeeded()
        window.displayIfNeeded()
        return window
    }

    static func settleWindow(_ window: NSWindow, durationMilliseconds: Int) async {
        let deadline = Date().addingTimeInterval(Double(durationMilliseconds) / 1000.0)
        while Date() < deadline {
            window.layoutIfNeeded()
            window.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(30))
        }
        window.layoutIfNeeded()
        window.displayIfNeeded()
    }

    static func settleWindowAndWebViews(_ window: NSWindow, expectedPreviewTheme: String) async {
        await settleWindow(window, durationMilliseconds: 450)
        guard let frameView = window.contentView?.superview else { return }

        let deadline = Date().addingTimeInterval(6.0)
        while Date() < deadline {
            let webViews = collectWebViews(in: frameView)
            if !webViews.isEmpty {
                var allReady = true
                for webView in webViews {
                    if webView.isLoading || webView.bounds.width < 10 || webView.bounds.height < 10 {
                        allReady = false
                        break
                    }
                    if await !isPreviewRendered(webView, expectedTheme: expectedPreviewTheme) {
                        allReady = false
                        break
                    }
                }
                if allReady { break }
            }
            window.layoutIfNeeded()
            window.displayIfNeeded()
            try? await Task.sleep(for: .milliseconds(60))
        }
        await settleWindow(window, durationMilliseconds: 300)
    }

    static func renderCompositePNG(of window: NSWindow) async throws -> Data {
        let frameView = try XCTUnwrap(window.contentView?.superview ?? window.contentView)
        frameView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        let bounds = frameView.bounds
        let scale: CGFloat = 2.0
        let bitmap = try XCTUnwrap(
            NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: max(1, Int((bounds.width * scale).rounded())),
                pixelsHigh: max(1, Int((bounds.height * scale).rounded())),
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            )
        )
        bitmap.size = bounds.size
        frameView.cacheDisplay(in: bounds, to: bitmap)

        let webViews = collectWebViews(in: frameView)
        if !webViews.isEmpty, let context = NSGraphicsContext(bitmapImageRep: bitmap) {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            for webView in webViews where !webView.isHiddenOrHasHiddenAncestor && webView.bounds.width > 1 {
                if let snapshot = await snapshotWebView(webView) {
                    let targetRect = webView.convert(webView.bounds, to: frameView)
                    snapshot.draw(in: targetRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                }
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    static func makeSampleWorkspace(bundle: Bundle) throws -> ThemeVisualSampleWorkspace {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("plainsong-theme-visual-\(UUID().uuidString)", isDirectory: true)
        let root = container.appendingPathComponent("plainsong-blog", isDirectory: true)
        let drafts = root.appendingPathComponent("drafts", isDirectory: true)
        try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)

        let fixtureURL = try XCTUnwrap(bundle.url(forResource: "kitchen-sink", withExtension: "md"))
        let primaryURL = root.appendingPathComponent("kitchen-sink.md")
        try Data(String(contentsOf: fixtureURL, encoding: .utf8).utf8).write(to: primaryURL)

        let mdxURL = root.appendingPathComponent("studio-notes.mdx")
        try Data("""
        ---
        title: ASCII Frost Design Log
        date: 2026-12-03
        tags: [design, glassmorphism, ascii]
        ---

        # ASCII Frost Studio Notes
        """.utf8).write(to: mdxURL)

        let draftURL = drafts.appendingPathComponent("wave-field.md")
        try Data("# Wave Field\n\n$$\\psi(x, y, t) = \\sin(x)\\cos(y)$$\n".utf8).write(to: draftURL)

        return ThemeVisualSampleWorkspace(
            rootURL: root,
            primaryDocumentURL: primaryURL,
            recentURLs: [primaryURL, mdxURL, draftURL, root]
        )
    }

    private static func isPreviewRendered(_ webView: WKWebView, expectedTheme: String) async -> Bool {
        let script = """
        (() => {
            const root = document.getElementById('preview-root');
            const theme = document.documentElement.dataset.theme || '';
            return Boolean(root && root.childElementCount > 0 && theme === '\(expectedTheme)');
        })()
        """
        return await withCheckedContinuation { continuation in
            webView.evaluateJavaScript(script, completionHandler: { value, _ in
                continuation.resume(returning: (value as? Bool) ?? false)
            })
        }
    }

    private static func snapshotWebView(_ webView: WKWebView) async -> NSImage? {
        let config = WKSnapshotConfiguration()
        config.rect = webView.bounds
        config.snapshotWidth = NSNumber(value: Double(webView.bounds.width))
        config.afterScreenUpdates = true
        return await withCheckedContinuation { continuation in
            webView.takeSnapshot(with: config) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    private static func collectWebViews(in view: NSView) -> [WKWebView] {
        var found: [WKWebView] = []
        if let webView = view as? WKWebView {
            found.append(webView)
        }
        for subview in view.subviews {
            found.append(contentsOf: collectWebViews(in: subview))
        }
        return found
    }
}
