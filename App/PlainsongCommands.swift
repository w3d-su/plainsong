import AppKit
import Carbon
import Combine
import EditorKit
import Foundation
import MarkdownCore
import PreviewKit
import SwiftUI

enum PlainsongMenuKeyBinding {
    static let ansiFKeyCode = UInt32(kVK_ANSI_F), carbonModifiers = UInt32(cmdKey | shiftKey)
}

extension PreviewLineBreaks {
    var displayName: String {
        self == .standard ? "Standard Markdown" : "Preserve Single Line Breaks"
    }
}

struct InspectorToggleCommands: Commands {
    @ObservedObject var menuState: InspectorMenuState
    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button(menuState.isKeyWindowInspectorPresented == true ? "Hide Inspector" : "Show Inspector") {
                menuState.toggleKeyWindowInspector()
            }.keyboardShortcut("i", modifiers: [.control, .command])
                .disabled(menuState.isKeyWindowInspectorPresented == nil)
        }
    }
}

struct MenuBarSnapshot: Equatable {
    var hasOpenDocument = false, canReplace = false, canSave = false, canSaveAs = false
    var canExportHTML = false, canUseWorkspaceSearch = false, hasActiveWorkspaceWindow = false
    var layoutModeCommandTitle = "Show Preview", recentItemURLs: [URL] = []

    @MainActor init(appState: AppState) {
        self.init(appState: appState, recentItemURLs: appState.registry.recentItemURLs)
    }

    @MainActor init(appState: AppState?, recentItemURLs: [URL]) {
        self.recentItemURLs = appState?.registry.recentItemURLs ?? recentItemURLs; guard let appState else { return }
        hasOpenDocument = appState.hasOpenDocument; canSave = appState.canSave; canSaveAs = appState.canSaveAs
        canReplace = appState.hasOpenDocument && appState.editorFindHost.ui.isReplaceRowActive
            && appState.editorFindHost.ui.replacementValidity == .valid
        canExportHTML = appState.canExportCurrentDocumentAsHTML; canUseWorkspaceSearch = appState.canUseWorkspaceSearch
        layoutModeCommandTitle = appState.layoutModeCommandTitle; hasActiveWorkspaceWindow = true
    }
}

@MainActor final class MenuBarState: ObservableObject {
    @Published private(set) var snapshot: MenuBarSnapshot
    private var sub: AnyCancellable?, facadeID: ObjectIdentifier?, registryID: ObjectIdentifier?
    private let overriddenFacade: AppState?

    init(appState: AppState? = nil) {
        overriddenFacade = appState; let target = appState ?? KeyWindowRouter.shared.menuTarget(defaultFacade: nil)
        let reg = appState ?? Self.regFacade(for: target)
        snapshot = MenuBarSnapshot(appState: target, recentItemURLs: reg?.registry.recentItemURLs ?? [])
        bind(target: target, reg: reg)
    }

    private func bind(target: AppState?, reg: AppState?) {
        facadeID = target.map(ObjectIdentifier.init); registryID = reg.map { ObjectIdentifier($0.registry) }
        var sources = [
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.didBecomeMainNotification,
            NSWindow.didResignMainNotification, NSWindow.willCloseNotification, AppState.exportHTMLWindowRegistered,
        ].map { NotificationCenter.default.publisher(for: $0).map { @Sendable _ in () }.eraseToAnyPublisher() }
        sources.append(KeyWindowRouter.shared.objectWillChange.map { _ in () }.eraseToAnyPublisher())
        if let target { sources.append(target.objectWillChange.map { _ in () }.eraseToAnyPublisher()) }
        if let reg {
            sources.append(reg.registry.objectWillChange.map { _ in () }.eraseToAnyPublisher())
            sources.append(reg.registry.menuEnablementDidChange.eraseToAnyPublisher())
        }
        sub = Publishers.MergeMany(sources).receive(on: RunLoop.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private static func regFacade(for target: AppState?) -> AppState? {
        target ?? KeyWindowRouter.shared.firstLiveFacade ?? WorkspaceSceneReopener.shared.knownOwner
    }

    private func refresh() {
        let target = overriddenFacade ?? KeyWindowRouter.shared.menuTarget(defaultFacade: nil)
        let reg = Self.regFacade(for: target)
        if target.map(ObjectIdentifier.init) != facadeID || reg.map({ ObjectIdentifier($0.registry) }) != registryID {
            bind(target: target, reg: reg)
        }
        let next = MenuBarSnapshot(appState: target, recentItemURLs: reg?.registry.recentItemURLs ?? [])
        if next != snapshot { snapshot = next }
    }
}

private struct PreferencesMenus: View {
    @ObservedObject var pref: PlainsongPreferences
    let isTheme: Bool

    var body: some View {
        if isTheme {
            let choices = pref.editorThemePickerSections, appB = pref.bind(\.appAppearance, pref.setAppAppearance)
            let thmB = pref.bind(\.editorThemeIdentifier) { pref.selectEditorTheme(identifier: $0) }
            Picker("Appearance", selection: appB) { ForEach(AppAppearance.allCases) { Text($0.displayName).tag($0) } }
                .pickerStyle(.menu)
            Picker("Editor Theme", selection: thmB) {
                Section("Built-in") { ForEach(choices.builtIn) { Text($0.name).tag($0.id) } }; if !choices.imported
                    .isEmpty { Section("Imported") { ForEach(choices.imported) { Text($0.name).tag($0.id) } } }
            }.pickerStyle(.menu)
        } else {
            let lbB = pref.bind(\.previewLineBreaks, pref.setPreviewLineBreaks)
            Menu("Line Breaks") {
                Picker("Show Single Line Breaks", selection: lbB) {
                    ForEach(PreviewLineBreaks.allCases, id: \.self) { Text($0.displayName).tag($0) }
                }.pickerStyle(.inline)
            }
        }
    }
}

struct PlainsongCommands: Commands {
    @ObservedObject var menuBarState: MenuBarState
    let preferences: PlainsongPreferences
    @Environment(\.openWindow) private var openWindow

    private var target: AppState? {
        KeyWindowRouter.shared.menuTarget(defaultFacade: nil)
    }

    private var snap: MenuBarSnapshot {
        menuBarState.snapshot
    }

    private func fileCmd(_ action: @escaping (AppState) -> Void) {
        WorkspaceSceneReopener.shared.performFileCommand(
            openScene: { openWindow(id: WorkspaceSceneReopener.sceneID) }, action: action
        )
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New File") { fileCmd { $0.newFile() } }.keyboardShortcut("n", modifiers: .command); Divider()
            Button("Open...") { fileCmd { $0.openFile() } }.keyboardShortcut("o", modifiers: .command)
            Menu("Open Recent") {
                if snap.recentItemURLs.isEmpty { Text("No Recent Items") } else {
                    ForEach(snap.recentItemURLs, id: \.self) { url in
                        Button(url.lastPathComponent) { fileCmd { $0.openExternalFile(url) } }
                    }
                }
            }
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save") { target?.save() }.keyboardShortcut("s", modifiers: .command).disabled(!snap.canSave)
            Button("Save As…") { target?.saveAs() }.keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!snap.canSaveAs)
        }
        CommandGroup(after: .importExport) {
            Button("Export as HTML…") { target?.exportCurrentDocumentAsHTML() }.disabled(!snap.canExportHTML)
                .accessibilityIdentifier(ExportHTMLAccessibility.command).accessibilityLabel("Export as HTML")
            Button("Export as PDF…") { target?.exportCurrentDocumentAsPDF() }.disabled(!snap.canExportHTML)
                .accessibilityIdentifier(ExportPDFAccessibility.command).accessibilityLabel("Export as PDF")
        }
        CommandGroup(replacing: .printItem) {
            Button("Print…") { target?.printCurrentDocument() }.keyboardShortcut("p", modifiers: .command)
                .disabled(!snap.canExportHTML).accessibilityIdentifier(ExportPDFAccessibility.printCommand)
                .accessibilityLabel("Print")
        }
        CommandGroup(after: .pasteboard) {
            Divider(); docBtn("Find…", "f") { EditorFindCommandDelivery.performShowFind() }
            Button("Find and Replace…") { EditorFindCommandDelivery.performShowFindAndReplace() }
                .disabled(!snap.hasOpenDocument)
            docBtn("Find Next", "g") { EditorFindCommandDelivery.performFindNext() }
            docBtn("Find Previous", "g", [.command, .shift]) { EditorFindCommandDelivery.performFindPrevious() }
            docBtn("Use Selection for Find", "e") { EditorFindCommandDelivery.performUseSelectionForFind() }
            Button("Replace") { EditorFindCommandDelivery.performReplace() }.disabled(!snap.canReplace)
            Button("Replace All") { EditorFindCommandDelivery.performReplaceAll() }.disabled(!snap.canReplace)
        }
        CommandGroup(after: .sidebar) {
            Divider(); docBtn(snap.layoutModeCommandTitle, "p", [.command, .shift]) { target?.cycleLayoutMode() }
            Button("Toggle Workspace Search") { PlainsongWorkspaceSearchKeyAction.performIfAvailable() }
                .keyboardShortcut("f", modifiers: [.command, .shift]).disabled(!snap.canUseWorkspaceSearch)
            Divider(); PreferencesMenus(pref: preferences, isTheme: true)
        }
        CommandMenu("Format") {
            fmt("Bold", .format(.bold), "b"); fmt("Italic", .format(.italic), "i"); fmt("Link", .format(.link), "k")
            fmt("Strikethrough", .format(.strikethrough), "x", [.control, .command])
            fmt("Inline Code", .format(.inlineCode)); fmt("Insert Inline Math", .format(.insertInlineMath))
            fmt("Insert Display Math", .format(.insertDisplayMath)); Divider()
            ForEach(1 ... 6, id: \.self) { fmt("Heading \($0)",
                                               .format(.heading(level: $0)), KeyEquivalent(Character("\($0)"))) }
            fmt("Paragraph", .format(.paragraph), "0"); Divider()
            fmt("Quote", .format(.quote), "q", [.command, .shift])
            fmt("Code Fence", .format(.codeFence), "k", [.command, .shift])
            fmt("Toggle Checkbox", .toggleCheckbox, "l"); fmt("Format Table", .formatTable, "f", [.option, .command])
            Divider(); PreferencesMenus(pref: preferences, isTheme: false)
        }
    }

    private func docBtn(
        _ title: String, _ key: KeyEquivalent, _ mods: SwiftUI.EventModifiers = .command, _ action: @escaping () -> Void
    ) -> some View {
        Button(title, action: action).keyboardShortcut(key, modifiers: mods).disabled(!snap.hasOpenDocument)
    }

    @ViewBuilder private func fmt(
        _ title: String, _ cmd: MarkdownEditCommand, _ key: KeyEquivalent? = nil,
        _ mods: SwiftUI.EventModifiers = .command
    ) -> some View {
        if let key {
            docBtn(title, key, mods) { EditorCommandDispatcher.perform(cmd) }
        } else { Button(title) { EditorCommandDispatcher.perform(cmd) }.disabled(!snap.hasOpenDocument) }
    }
}
