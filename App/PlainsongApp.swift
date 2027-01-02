import AppKit
import Carbon
import EditorKit
import MarkdownCore
import SwiftUI

@MainActor
func makePlainsongAppState(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppState {
    #if DEBUG
        if environment[DebugWorkspaceSearchFixture.environmentKey]?.isEmpty == false
            || environment[DebugEditorFindFixture.environmentKey]?.isEmpty == false
        {
            return DebugWorkspaceSearchFixture.makeIsolatedAppState()
        }
    #endif
    return AppState()
}

/// App entry point. Scenes only — state lives in `AppState` (project-reference.md §4).
@main
struct PlainsongApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @NSApplicationDelegateAdaptor(PlainsongApplicationDelegate.self) private var appDelegate
    @StateObject private var appState: AppState
    /// Menu enablement observes this deduplicated snapshot, never `AppState` directly
    /// (see `MenuBarState` for why the menu must not track high-churn publishes).
    @StateObject private var menuBarState: MenuBarState
    @StateObject private var inspectorMenuState = InspectorMenuState.shared
    @StateObject private var updateCenter: AppUpdateCenter

    init() {
        let state = makePlainsongAppState()
        _appState = StateObject(wrappedValue: state)
        WorkspaceSceneReopener.shared.remember(state)
        _menuBarState = StateObject(wrappedValue: MenuBarState())
        let center = AppUpdateCenter.make()
        center.startUpdaterAfterFirstWorkspaceWindow()
        _updateCenter = StateObject(wrappedValue: center)
        // Find menu actions → the originating editor's window (§5.1).
        EditorFindCommandDelivery.installHooks()
        // Hosted tests keep the macOS appearance whatever the user's saved choice is.
        if !AppState.isRunningUnderXCTest {
            AppAppearanceController.shared.bind(to: state.preferences)
        }
    }

    var body: some Scene {
        WindowGroup(id: WorkspaceSceneReopener.sceneID) {
            WindowFacadeRoot(owner: appState)
                .tint(.accentColor)
                .onAppear { appDelegate.appState = appState }
        }
        .defaultSize(width: 1280, height: 800)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            if #available(macOS 27.0, *) { SidebarCommands() }
            InspectorToggleCommands(menuState: inspectorMenuState)
            PlainsongCommands(menuBarState: menuBarState, preferences: appState.preferences)
            if let checkForUpdates = updateCenter.checkForUpdatesModel {
                CommandGroup(after: .appInfo) { CheckForUpdatesButton(model: checkForUpdates) }
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active { appState.flushAutosaveIfNeeded() }
        }

        Settings {
            SettingsView(updateSettings: updateCenter.settingsModel)
                .environmentObject(appState)
                .tint(.accentColor)
        }
    }
}

@MainActor
final class PlainsongApplicationDelegate: NSObject, NSApplicationDelegate {
    #if DEBUG
        private var didHandleDebugFixtureRequest = false
        private var debugEditorFindFixture: DebugEditorFindFixture.CreatedFixture?
        private var debugEditorFindCleanupToken: String?
        private var debugEditorFindCleanupTask: Task<Void, Never>?
        private var debugFixtureURL: URL?
    #endif

    weak var appState: AppState? {
        didSet {
            #if DEBUG
                handleDebugFixtureRequestIfNeeded()
            #endif
        }
    }

    func applicationWillFinishLaunching(_: Notification) {
        // Before SwiftUI creates the first window, so no window is created tab-capable.
        KeyWindowRouter.disableAutomaticWindowTabbing()
        // And so the first window opens in the saved appearance instead of switching later.
        AppAppearanceController.shared.applyCurrentAppearance()
    }

    func applicationDidFinishLaunching(_: Notification) {
        Task { @MainActor in
            await Task.yield()
            WorkspaceSceneReopener.shared.noteLaunchSettled()
        }
    }

    func applicationDidBecomeActive(_: Notification) {
        PlainsongWorkspaceSearchHotKey.activate()
    }

    func applicationWillResignActive(_: Notification) {
        PlainsongWorkspaceSearchHotKey.deactivate()
    }

    func applicationWillTerminate(_: Notification) {
        // `applicationShouldTerminate` already flushed. This app-global flush is a backstop
        // for a terminate path that skipped it.
        appState?.flushAutosaveIfNeeded()
        PlainsongWorkspaceSearchHotKey.tearDown()
        #if DEBUG
            _ = cleanUpDebugEditorFindFixtureIfNeeded()
            debugEditorFindCleanupTask?.cancel()
            debugEditorFindCleanupTask = nil
            if let debugFixtureURL { try? FileManager.default.removeItem(at: debugFixtureURL) }
            DebugWorkspaceSearchFixture.clearIsolatedDefaults()
        #endif
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        if let appState, !appState.prepareForTermination() { return .terminateCancel }
        #if DEBUG
            guard cleanUpDebugEditorFindFixtureIfNeeded() else { return .terminateCancel }
        #endif
        return .terminateNow
    }

    #if DEBUG
        /// Debug-only workspace entry points run once after `appState` is wired. The UI-test
        /// fixture is created by the sandboxed app inside its own container, then enters the same
        /// production workspace-open path without recording test state as a user recent item.
        private func handleDebugFixtureRequestIfNeeded() {
            guard !didHandleDebugFixtureRequest, let appState else { return }
            let env = ProcessInfo.processInfo.environment
            if let id = env[DebugEditorFindFixture.environmentKey], !id.isEmpty {
                didHandleDebugFixtureRequest = true
                do {
                    let fixture = try DebugEditorFindFixture.create(identifier: id)
                    debugEditorFindFixture = fixture
                    debugEditorFindCleanupToken = env[DebugEditorFindFixture.cleanupTokenEnvironmentKey]
                    startCleanupPolling()
                    Task { @MainActor in
                        await Task.yield()
                        appState.openDebugUITestWorkspaceFixture(fixture.workspaceURL)
                    }
                } catch { assertionFailure("Could not create Debug editor-find fixture: \(error)") }
            } else if let id = env[DebugWorkspaceSearchFixture.environmentKey], !id.isEmpty {
                didHandleDebugFixtureRequest = true
                do {
                    let url = try DebugWorkspaceSearchFixture.create(identifier: id)
                    debugFixtureURL = url
                    Task { @MainActor in
                        await Task.yield()
                        appState.openDebugUITestWorkspaceFixture(url)
                    }
                } catch { assertionFailure("Could not create Debug workspace-search fixture: \(error)") }
            } else if let path = env["PLAINSONG_DEBUG_OPEN_WORKSPACE"], !path.isEmpty {
                didHandleDebugFixtureRequest = true
                let url = URL(fileURLWithPath: path, isDirectory: true)
                Task { @MainActor in
                    await Task.yield()
                    appState.openExternalFile(url)
                }
            }
        }

        private func startCleanupPolling() {
            guard debugEditorFindCleanupTask == nil, let token = debugEditorFindCleanupToken, !token.isEmpty else {
                return
            }
            debugEditorFindCleanupTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled, let self, let fixture = debugEditorFindFixture else { return }
                    let request = cleanupPasteboard(token: token).string(
                        forType: NSPasteboard.PasteboardType(DebugEditorFindFixture.cleanupRequestPasteboardType)
                    )
                    if let request, DebugEditorFindFixture.cleanupRequestMatches(
                        fixtureIdentifier: fixture.identifier, cleanupToken: token, request: request
                    ) {
                        // A refused quit returns here, and the next turn asks again.
                        NSApplication.shared.terminate(nil)
                    }
                }
            }
        }

        /// Graceful Quit cleanup is synchronous. A receipt is published only after the
        /// app-owned handle has verified that its exact no-follow fixture entry is absent.
        private func cleanUpDebugEditorFindFixtureIfNeeded() -> Bool {
            guard let fixture = debugEditorFindFixture else { return true }
            do { try fixture.remove() } catch { return false }
            if let token = debugEditorFindCleanupToken, !token.isEmpty {
                let pasteboard = cleanupPasteboard(token: token)
                pasteboard.clearContents()
                let receipt = DebugEditorFindFixture.cleanupReceipt(identifier: fixture.identifier, token: token)
                let type = NSPasteboard.PasteboardType(DebugEditorFindFixture.cleanupReceiptPasteboardType)
                guard pasteboard.setString(receipt, forType: type), pasteboard.string(forType: type) == receipt else {
                    return false
                }
            }
            debugEditorFindFixture = nil
            debugEditorFindCleanupToken = nil
            debugEditorFindCleanupTask?.cancel()
            debugEditorFindCleanupTask = nil
            return true
        }

        private func cleanupPasteboard(token: String) -> NSPasteboard {
            NSPasteboard(name: NSPasteboard.Name(DebugEditorFindFixture.cleanupPasteboardName(token: token)))
        }
    #endif
}

/// Owns an app-active-only Carbon hot key for ⇧⌘F.
///
/// On the affected macOS runtime, physical ⇧⌘F is consumed between the session and
/// annotated-session event stages, before `NSEvent`, local monitors, `sendEvent`, or responder-chain
/// overrides can receive it. The evidence is consistent with pre-AppKit key-equivalent/global-hot-key
/// resolution; the exact owner is not exposed by the event pipeline. Carbon hot keys are resolved
/// before that loss, so register while Plainsong is active and unregister immediately on resign.
@MainActor
enum PlainsongWorkspaceSearchHotKey {
    private static let signature: OSType = 0x504C_534E
    private static let identifierValue: UInt32 = 1
    private static var eventHandler: EventHandlerRef?
    private static var hotKey: EventHotKeyRef?

    private static let eventHandlerCallback: EventHandlerUPP = { _, event, _ in
        guard let event else { return OSStatus(eventNotHandledErr) }
        var candidate = EventHotKeyID()
        var actualSize = 0
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, &actualSize, &candidate
        )
        guard status == noErr, actualSize == MemoryLayout<EventHotKeyID>.size,
              candidate.signature == signature, candidate.id == identifierValue
        else { return OSStatus(eventNotHandledErr) }
        guard Thread.isMainThread else {
            Task { @MainActor in handlePress() }
            return noErr
        }
        return MainActor.assumeIsolated { handlePress() }
    }

    static var isRegistered: Bool {
        hotKey != nil
    }

    static func activate() {
        if eventHandler == nil {
            var eventType = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)
            )
            var ref: EventHandlerRef?
            guard InstallEventHandler(GetApplicationEventTarget(), eventHandlerCallback, 1, &eventType, nil, &ref) ==
                noErr,
                let ref else { return }
            eventHandler = ref
        }
        guard hotKey == nil else { return }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(PlainsongMenuKeyBinding.ansiFKeyCode), PlainsongMenuKeyBinding.carbonModifiers,
            EventHotKeyID(signature: signature, id: identifierValue),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyNoOptions), &ref
        )
        if status == noErr, let ref { hotKey = ref }
    }

    static func deactivate() {
        guard let current = hotKey else { return }
        if UnregisterEventHotKey(current) == noErr { hotKey = nil }
    }

    static func tearDown() {
        deactivate()
        guard let handler = eventHandler else { return }
        if RemoveEventHandler(handler) == noErr { eventHandler = nil }
    }

    static func matches(_ candidate: EventHotKeyID) -> Bool {
        candidate.signature == signature && candidate.id == identifierValue
    }

    @discardableResult
    static func handlePress() -> OSStatus {
        // A modal session or a sheet owns the keyboard: toggling the sidebar behind it would
        // unmount the view presenting the alert, and an open or save panel has its own ⇧⌘F.
        guard !modalPresentationOwnsKeyboard(modalWindow: NSApp.modalWindow, keyWindow: NSApp.keyWindow) else {
            return OSStatus(eventNotHandledErr)
        }
        PlainsongWorkspaceSearchKeyAction.performIfAvailable()
        return noErr
    }

    static func modalPresentationOwnsKeyboard(modalWindow: NSWindow?, keyWindow: NSWindow?) -> Bool {
        if modalWindow != nil { return true }
        guard let keyWindow else { return false }
        // `sheets` also holds a sheet that is queued or still animating in.
        return keyWindow.isSheet || keyWindow.sheetParent != nil
            || keyWindow.attachedSheet != nil || !keyWindow.sheets.isEmpty
    }
}

/// Shared action used by the Carbon hot key (and tests).
enum PlainsongWorkspaceSearchKeyAction {
    /// - Returns: `true` when the workspace-search mode was toggled.
    @MainActor
    @discardableResult
    static func performIfAvailable() -> Bool {
        // No target still consumes the Carbon event (`handlePress` ignores this Bool).
        guard let appState = KeyWindowRouter.shared.menuTarget(defaultFacade: nil),
              appState.canUseWorkspaceSearch
        else { return false }
        appState.toggleWorkspaceSearch()
        return true
    }
}
