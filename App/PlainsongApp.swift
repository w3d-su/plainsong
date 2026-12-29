import AppKit
import Carbon
import Darwin
import EditorKit
import Foundation
import MarkdownCore
import SwiftUI

@MainActor func makePlainsongAppState(environment: [String: String] = ProcessInfo.processInfo.environment) -> AppState {
    #if DEBUG
        if environment[DebugWorkspaceSearchFixture.environmentKey]?.isEmpty == false
            || environment[DebugEditorFindFixture.environmentKey]?.isEmpty == false
        { return DebugWorkspaceSearchFixture.makeIsolatedAppState() }
    #endif
    return AppState()
}

@main struct PlainsongApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @NSApplicationDelegateAdaptor(PlainsongApplicationDelegate.self) private var appDelegate
    @StateObject private var appState: AppState
    @StateObject private var menuBarState = MenuBarState()
    @StateObject private var inspectorMenuState = InspectorMenuState.shared
    @StateObject private var updateCenter: AppUpdateCenter

    init() {
        let state = makePlainsongAppState(); _appState = StateObject(wrappedValue: state)
        WorkspaceSceneReopener.shared.remember(state)
        let center = AppUpdateCenter.make(); center.startUpdaterAfterFirstWorkspaceWindow()
        _updateCenter = StateObject(wrappedValue: center); EditorFindCommandDelivery.installHooks()
        if !AppState.isRunningUnderXCTest { AppAppearanceController.shared.bind(to: state.preferences) }
    }

    var body: some Scene {
        WindowGroup(id: WorkspaceSceneReopener.sceneID) {
            WindowFacadeRoot(owner: appState).tint(.accentColor).onAppear { appDelegate.appState = appState }
        }.defaultSize(width: 1280, height: 800).handlesExternalEvents(matching: ["*"]).commands {
            if #available(macOS 27.0, *) { SidebarCommands() }; InspectorToggleCommands(menuState: inspectorMenuState)
            PlainsongCommands(menuBarState: menuBarState, preferences: appState.preferences)
            if let check = updateCenter.checkForUpdatesModel {
                CommandGroup(after: .appInfo) { CheckForUpdatesButton(model: check) }
            }
        }.onChange(of: scenePhase) { _, phase in if phase != .active { appState.flushAutosaveIfNeeded() } }
        Settings {
            SettingsView(updateSettings: updateCenter.settingsModel).environmentObject(appState).tint(.accentColor)
        }
    }
}

@MainActor final class PlainsongApplicationDelegate: NSObject, NSApplicationDelegate {
    #if DEBUG
        private var didHandleDebugFixture = false, debugEditorFindFixture: DebugEditorFindFixture.CreatedFixture?
        private var debugEditorFindCleanupToken: String?, debugFixtureURL: URL?, debugCleanupTask: Task<Void, Never>?
    #endif

    weak var appState: AppState? {
        didSet {
            #if DEBUG
                handleDebugFixtureIfNeeded()
            #endif
        }
    }

    func applicationWillFinishLaunching(_: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false; AppAppearanceController.shared.applyCurrentAppearance()
    }

    func applicationDidFinishLaunching(_: Notification) {
        Task { @MainActor in await Task.yield(); WorkspaceSceneReopener.shared.noteLaunchSettled() }
    }

    func applicationDidBecomeActive(_: Notification) {
        PlainsongWorkspaceSearchHotKey.activate()
    }

    func applicationWillResignActive(_: Notification) {
        PlainsongWorkspaceSearchHotKey.deactivate()
    }

    func applicationWillTerminate(_: Notification) {
        appState?.flushAutosaveIfNeeded(); PlainsongWorkspaceSearchHotKey.tearDown()
        #if DEBUG
            _ = cleanUpDebugEditorFindFixture(); debugCleanupTask?.cancel(); debugCleanupTask = nil
            if let debugFixtureURL { try? FileManager.default.removeItem(at: debugFixtureURL) }
            DebugWorkspaceSearchFixture.clearIsolatedDefaults()
        #endif
    }

    func applicationShouldTerminate(_: NSApplication) -> NSApplication.TerminateReply {
        if let appState, !appState.prepareForTermination() { return .terminateCancel }
        #if DEBUG
            guard cleanUpDebugEditorFindFixture() else { return .terminateCancel }
        #endif
        return .terminateNow
    }

    #if DEBUG
        private func handleDebugFixtureIfNeeded() {
            guard !didHandleDebugFixture, let appState else { return }; let env = ProcessInfo.processInfo.environment
            let deferOpen: (@escaping @MainActor () -> Void) -> Void = { action in
                self.didHandleDebugFixture = true; Task { @MainActor in await Task.yield(); action() }
            }
            if let id = env[DebugEditorFindFixture.environmentKey], !id.isEmpty {
                do {
                    let fix = try DebugEditorFindFixture.create(identifier: id); debugEditorFindFixture = fix
                    let tok = env[DebugEditorFindFixture.cleanupTokenEnvironmentKey]; debugEditorFindCleanupToken = tok
                    if let tok, !tok.isEmpty, debugCleanupTask == nil { startCleanupPoller(token: tok) }
                    deferOpen { appState.openDebugUITestWorkspaceFixture(fix.workspaceURL) }
                } catch { didHandleDebugFixture = true; assertionFailure("Debug editor-find fixture: \(error)") }
            } else if let id = env[DebugWorkspaceSearchFixture.environmentKey], !id.isEmpty {
                do {
                    let url = try DebugWorkspaceSearchFixture.create(identifier: id); debugFixtureURL = url
                    deferOpen { appState.openDebugUITestWorkspaceFixture(url) }
                } catch { didHandleDebugFixture = true; assertionFailure("Debug search fixture: \(error)") }
            } else if let path = env["PLAINSONG_DEBUG_OPEN_WORKSPACE"], !path.isEmpty {
                deferOpen { appState.openExternalFile(URL(fileURLWithPath: path, isDirectory: true)) }
            }
        }

        private func startCleanupPoller(token tok: String) {
            let reqType = NSPasteboard.PasteboardType(DebugEditorFindFixture.cleanupRequestPasteboardType)
            let pbName = NSPasteboard.Name(DebugEditorFindFixture.cleanupPasteboardName(token: tok))
            debugCleanupTask = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled, let self, let cur = debugEditorFindFixture else { return }
                    if let req = NSPasteboard(name: pbName).string(forType: reqType),
                       DebugEditorFindFixture.cleanupRequestMatches(
                           fixtureIdentifier: cur.identifier, cleanupToken: tok, request: req
                       ) { NSApplication.shared.terminate(nil); return }
                }
            }
        }

        private func cleanUpDebugEditorFindFixture() -> Bool {
            guard let fix = debugEditorFindFixture else { return true }
            do { try fix.remove() } catch { return false }
            if let tok = debugEditorFindCleanupToken, !tok.isEmpty {
                let pb = NSPasteboard(name: .init(DebugEditorFindFixture.cleanupPasteboardName(token: tok)))
                let receipt = DebugEditorFindFixture.cleanupReceipt(identifier: fix.identifier, token: tok)
                let type = NSPasteboard.PasteboardType(DebugEditorFindFixture.cleanupReceiptPasteboardType)
                pb.clearContents(); guard pb.setString(receipt, forType: type), pb.string(forType: type) == receipt
                else { return false }
            }
            debugEditorFindFixture = nil; debugEditorFindCleanupToken = nil
            debugCleanupTask?.cancel(); debugCleanupTask = nil; return true
        }
    #endif
}

@MainActor enum PlainsongWorkspaceSearchHotKey {
    private static let signature: OSType = 0x504C_534E, identifierValue: UInt32 = 1
    private static var eventHandler: EventHandlerRef?, hotKey: EventHotKeyRef?

    private static let callback: EventHandlerUPP = { _, event, _ in
        guard let event else { return OSStatus(eventNotHandledErr) }; var cand = EventHotKeyID(), actualSize = 0
        let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, &actualSize, &cand
        )
        guard status == noErr, actualSize == MemoryLayout<EventHotKeyID>.size,
              cand.signature == signature, cand.id == identifierValue else { return OSStatus(eventNotHandledErr) }
        guard Thread.isMainThread else { Task { @MainActor in handlePress() }; return noErr }
        return MainActor.assumeIsolated { handlePress() }
    }

    static var isRegistered: Bool {
        hotKey != nil
    }

    static func activate() {
        if eventHandler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            var ref: EventHandlerRef?
            guard InstallEventHandler(GetApplicationEventTarget(), callback, 1, &type, nil, &ref) == noErr,
                  let ref else { return }
            eventHandler = ref
        }
        guard hotKey == nil else { return }; var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(PlainsongMenuKeyBinding.ansiFKeyCode), PlainsongMenuKeyBinding.carbonModifiers,
            EventHotKeyID(signature: signature, id: identifierValue),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyNoOptions), &ref
        )
        if status == noErr, let ref { hotKey = ref }
    }

    static func deactivate() {
        if let cur = hotKey, UnregisterEventHotKey(cur) == noErr { hotKey = nil }
    }

    static func tearDown() {
        deactivate(); if let handler = eventHandler, RemoveEventHandler(handler) == noErr { eventHandler = nil }
    }

    static func matches(_ cand: EventHotKeyID) -> Bool {
        cand.signature == signature && cand.id == identifierValue
    }

    @discardableResult static func handlePress() -> OSStatus {
        guard !modalPresentationOwnsKeyboard(modalWindow: NSApp.modalWindow, keyWindow: NSApp.keyWindow) else {
            return OSStatus(eventNotHandledErr)
        }
        PlainsongWorkspaceSearchKeyAction.performIfAvailable(); return noErr
    }

    static func modalPresentationOwnsKeyboard(modalWindow: NSWindow?, keyWindow: NSWindow?) -> Bool {
        modalWindow != nil || keyWindow.map {
            $0.isSheet || $0.sheetParent != nil || $0.attachedSheet != nil || !$0.sheets.isEmpty
        } ?? false
    }
}

enum PlainsongWorkspaceSearchKeyAction {
    @MainActor @discardableResult static func performIfAvailable() -> Bool {
        guard let app = KeyWindowRouter.shared.menuTarget(defaultFacade: nil),
              app.canUseWorkspaceSearch else { return false }
        app.toggleWorkspaceSearch(); return true
    }
}

#if DEBUG
    private let lstatMode: @Sendable (URL) -> mode_t? = { url in
        var st = stat(); guard url.path.withCString({ Darwin.lstat($0, &st) == 0 }) else { return nil }
        return st.st_mode & S_IFMT
    }

    private let filterFixtureID: @Sendable (String) -> String = { id in
        String(String.UnicodeScalarView(id.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }.prefix(64)))
    }

    enum DebugEditorFindFixture {
        static let environmentKey = "PLAINSONG_DEBUG_EDITOR_FIND_FIXTURE", identifierPrefix = "f9-"
        static let cleanupTokenEnvironmentKey = "PLAINSONG_DEBUG_EDITOR_FIND_CLEANUP_TOKEN"
        static let cleanupReceiptPasteboardType = "app.plainsong.editor.debug.editor-find-cleanup"
        static let cleanupRequestPasteboardType = "app.plainsong.editor.debug.editor-find-cleanup-request"
        static let staleFixtureAge: TimeInterval = 3600

        enum FixtureError: Error, Equatable {
            case invalidIdentifier, fixtureAlreadyExists, unsafeFixturesRoot
            case unsafeCreatedFixture, fixtureRemovalDidNotComplete
        }

        final class CreatedFixture {
            let identifier: String, workspaceURL: URL; private let fixturesRoot: URL
            private var isVerifiedRemoved = false
            init(identifier: String, workspaceURL: URL, fixturesRoot: URL) {
                self.identifier = identifier; self.workspaceURL = workspaceURL; self.fixturesRoot = fixturesRoot
            }

            func remove(fileManager fm: FileManager = .default) throws {
                if isVerifiedRemoved { return }
                let root = fixturesRoot.standardizedFileURL, ws = workspaceURL.standardizedFileURL
                guard identifier.hasPrefix(DebugEditorFindFixture.identifierPrefix),
                      identifier == ws.lastPathComponent, ws.deletingLastPathComponent() == root,
                      lstatMode(root) != mode_t(S_IFLNK), lstatMode(ws) != mode_t(S_IFLNK)
                else { throw FixtureError.unsafeCreatedFixture }
                if fm.fileExists(atPath: ws.path) { try fm.removeItem(at: ws) }
                guard lstatMode(ws) == nil else { throw FixtureError.fixtureRemovalDidNotComplete }
                isVerifiedRemoved = true
            }
        }

        static func create(
            identifier: String, fileManager fm: FileManager = .default, now: Date = Date(),
            fixturesRootOverride: URL? = nil
        ) throws -> CreatedFixture {
            let validID = try validatedIdentifier(identifier)
            let defRoot = fm.temporaryDirectory.appendingPathComponent("PlainsongEditorFindUITests", isDirectory: true)
            let root = (fixturesRootOverride ?? defRoot).standardizedFileURL
            if let mode = lstatMode(root) {
                guard mode == mode_t(S_IFDIR) else { throw FixtureError.unsafeFixturesRoot }
            } else { try fm.createDirectory(at: root,
                                            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
            removeStaleEntries(in: root, prefix: identifierPrefix, excluding: validID, fm: fm, now: now)
            let wsURL = root.appendingPathComponent(validID, isDirectory: true)
            if lstatMode(wsURL) != nil { throw FixtureError.fixtureAlreadyExists }
            try fm.createDirectory(at: wsURL, withIntermediateDirectories: false)
            do {
                let src = "needle one\nneedle two\nneedle three\ncaseprobe\nCASEPROBE\n"
                    + "wordprobe\nwordprobeTail\nheadwordprobe\n" + String(repeating: "x ", count: 10001)
                try Data(src.utf8).write(to: wsURL.appendingPathComponent("editor-find.md"), options: .atomic)
            } catch { try? fm.removeItem(at: wsURL); throw error }
            return CreatedFixture(identifier: validID, workspaceURL: wsURL, fixturesRoot: root)
        }

        static func validatedIdentifier(_ id: String) throws -> String {
            guard !id.isEmpty, id.unicodeScalars.count <= 64, filterFixtureID(id) == id,
                  id.hasPrefix(identifierPrefix) else { throw FixtureError.invalidIdentifier }
            return id
        }

        static func cleanupReceipt(identifier: String, token: String) -> String {
            "removed:\(identifier):\(token)"
        }

        static func cleanupRequest(identifier: String, token: String) -> String {
            "quit:\(identifier):\(token)"
        }

        static func cleanupPasteboardName(token: String)
            -> String
        {
            "app.plainsong.editor.debug.editor-find-cleanup.\(token)"
        }

        static func cleanupRequestMatches(fixtureIdentifier: String, cleanupToken: String, request: String) -> Bool {
            !cleanupToken.isEmpty && request == cleanupRequest(identifier: fixtureIdentifier, token: cleanupToken)
        }
    }

    enum DebugWorkspaceSearchFixture {
        static let environmentKey = "PLAINSONG_DEBUG_WORKSPACE_SEARCH_FIXTURE", identifierPrefix = "ws4a-"
        static let staleFixtureAge: TimeInterval = 3600
        static let userDefaultsSuiteName = "app.plainsong.editor.DebugWorkspaceSearchFixture"
        enum FixtureError: Error { case invalidIdentifier }

        @MainActor static func makeIsolatedAppState() -> AppState {
            let ud = UserDefaults(suiteName: userDefaultsSuiteName)!; clearIsolatedDefaults(ud)
            return AppState(lastOpenedFileStore: DebugLastOpenedFileStore(), recentItemStore: DebugRecentItemStore(),
                            workspaceMutationOperationRecoveryStore: TransientMutationOperationStore(),
                            workspaceMutationTextRecoveryStore: TransientMutationTextStore(),
                            shouldRestoreLastOpenedFile: false, userDefaults: ud)
        }

        static func clearIsolatedDefaults(_ ud: UserDefaults? = UserDefaults(suiteName: userDefaultsSuiteName)) {
            ud?.removePersistentDomain(forName: userDefaultsSuiteName)
        }

        static func create(identifier: String, fileManager fm: FileManager = .default,
                           now: Date = Date()) throws -> URL
        {
            let safeID = filterFixtureID(identifier); guard !safeID.isEmpty
            else { throw FixtureError.invalidIdentifier }
            let root = fm.temporaryDirectory.appendingPathComponent("PlainsongUITests", isDirectory: true)
            try removeStaleFixtures(in: root, excluding: safeID, fileManager: fm, now: now)
            let wsURL = root.appendingPathComponent(safeID, isDirectory: true)
            let postsURL = wsURL.appendingPathComponent("posts", isDirectory: true)
            if fm.fileExists(atPath: wsURL.path) { try fm.removeItem(at: wsURL) }
            try fm.createDirectory(at: postsURL, withIntermediateDirectories: true)
            for (url, txt) in [
                (wsURL.appendingPathComponent("a-overview.md"), "前言\n搜尋 alpha\n"),
                (postsURL.appendingPathComponent("b-target.mdx"), "# 😀前言\n測試 搜尋 目標\n"),
                (wsURL.appendingPathComponent("z-last.md"), "最後一篇：搜尋\n"),
            ] {
                try Data(txt.utf8).write(to: url, options: .atomic)
            }
            return wsURL
        }

        static func removeStaleFixtures(
            in fixturesRoot: URL, excluding curID: String, fileManager fm: FileManager = .default, now: Date = Date()
        ) throws {
            if fm.fileExists(atPath: fixturesRoot.path) {
                removeStaleEntries(in: fixturesRoot, prefix: identifierPrefix, excluding: curID, fm: fm, now: now)
            }
        }
    }

    private func removeStaleEntries(in root: URL, prefix: String, excluding curID: String, fm: FileManager, now: Date) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let entries = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
        ) else { return }
        for entry in entries where entry.lastPathComponent != curID && entry.lastPathComponent.hasPrefix(prefix) {
            guard let vals = try? entry.resourceValues(forKeys: Set(keys)), vals.isDirectory == true,
                  vals.isSymbolicLink != true, let mod = vals.contentModificationDate,
                  now.timeIntervalSince(mod) >= 3600 else { continue }
            try? fm.removeItem(at: entry)
        }
    }

    final class DebugLastOpenedFileStore: LastOpenedFilePersisting {
        func save(_: URL) {}
        func restore() -> URL? {
            nil
        }
    }

    final class DebugRecentItemStore: RecentItemPersisting {
        func save(_: URL) {}
        func restore() -> [URL] {
            []
        }
    }
#endif
