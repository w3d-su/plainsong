import Carbon
import EditorKit
import MarkdownCore
import PreviewKit
import SwiftUI

/// Layout-independent Carbon binding for ⇧⌘F (Toggle Workspace Search).
enum PlainsongMenuKeyBinding {
    /// Physical ANSI F is stable when Zhuyin/Pinyin change produced characters.
    static let ansiFKeyCode = UInt32(kVK_ANSI_F)
    static let carbonModifiers = UInt32(cmdKey | shiftKey)
}

extension PreviewLineBreaks {
    var displayName: String {
        self == .standard ? "Standard Markdown" : "Preserve Single Line Breaks"
    }
}

/// View ▸ Appearance and View ▸ Editor Theme: quick switches for the preferences that
/// Settings › General and Settings › Editor edit (project-reference.md §11).
///
/// Its own observed view, so a preference publish refreshes these two submenus while the
/// rest of the menu keeps observing only `MenuBarState`. Both are app-global settings, so
/// they stay enabled with no document open and while Settings is key.
struct ThemeMenus: View {
    @ObservedObject var preferences: PlainsongPreferences

    var body: some View {
        Picker("Appearance", selection: Binding(
            get: { preferences.appAppearance }, set: { preferences.setAppAppearance($0) }
        )) {
            ForEach(AppAppearance.allCases) { Text($0.displayName).tag($0) }
        }
        .pickerStyle(.menu)

        let choices = preferences.editorThemePickerSections
        Picker("Editor Theme", selection: Binding(
            get: { preferences.editorThemeIdentifier }, set: { preferences.selectEditorTheme(identifier: $0) }
        )) {
            Section("Built-in") { ForEach(choices.builtIn) { Text($0.name).tag($0.id) } }
            if !choices.imported.isEmpty {
                Section("Imported") { ForEach(choices.imported) { Text($0.name).tag($0.id) } }
            }
        }
        .pickerStyle(.menu)
    }
}

extension LineBreakConversionOperation {
    /// Format ▸ Line Breaks titles. Each opens the confirmation sheet, hence the ellipsis.
    var menuTitle: String {
        switch self {
        case .softToHard: "Convert Soft Breaks to Hard Breaks…"
        case .hardToSoft: "Convert Hard Breaks to Soft Breaks…"
        case .softToParagraphs: "Convert Soft Breaks to Paragraphs…"
        }
    }
}

/// Format ▸ Line Breaks: the app-global preview setting, then the source conversions, which
/// need a document in the key workspace window. The focused editor refuses them during IME
/// composition (project-reference.md §6.3, §11).
struct LineBreakMenu: View {
    @ObservedObject var preferences: PlainsongPreferences
    let hasOpenDocument: Bool

    var body: some View {
        Menu("Line Breaks") {
            Picker("Show Single Line Breaks", selection: Binding(
                get: { preferences.previewLineBreaks }, set: { preferences.setPreviewLineBreaks($0) }
            )) {
                ForEach(PreviewLineBreaks.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            .pickerStyle(.inline)

            Divider()

            // No shortcuts: infrequent commands that open a sheet (owner, 2026-12-12).
            ForEach(LineBreakConversionOperation.allCases, id: \.self) { operation in
                Button(operation.menuTitle) { EditorCommandDispatcher.performLineBreakConversion(operation) }
                    .disabled(!hasOpenDocument)
            }
        }
    }
}

/// App menu commands (File additions, Save, View, Format).
///
/// Enablement and labels observe `MenuBarState` — a deduplicated post-mutation snapshot —
/// instead of the high-churn `AppState`, so items revalidate reliably (the launch-time menu
/// build can no longer freeze its initial disabled states) without rebuilding the menu on
/// every `AppState` publish. Actions still call straight into `AppState` /
/// `EditorCommandDispatcher`; only what the menu *displays* routes through the snapshot.
/// Save and Save As… observe `SaveMenuState` themselves (`SaveMenuItems`).
struct PlainsongCommands: Commands {
    @ObservedObject var menuBarState: MenuBarState
    /// Not observed here: only `ThemeMenus` and `LineBreakMenu` re-render when preferences publish.
    let preferences: PlainsongPreferences
    @Environment(\.openWindow) private var openWindow

    private var commandTarget: AppState? {
        KeyWindowRouter.shared.menuTarget(defaultFacade: nil)
    }

    private func performFileCommand(_ action: @escaping (AppState) -> Void) {
        WorkspaceSceneReopener.shared.performFileCommand(openScene: openWorkspaceScene, action: action)
    }

    private func openWorkspaceScene() {
        openWindow(id: WorkspaceSceneReopener.sceneID)
    }

    private var snapshot: MenuBarSnapshot {
        menuBarState.snapshot
    }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New File") {
                performFileCommand { $0.newFile() }
            }
            .keyboardShortcut("n", modifiers: .command)

            Divider()

            Button("Open...") {
                performFileCommand { $0.openFile() }
            }
            .keyboardShortcut("o", modifiers: .command)

            Menu("Open Recent") {
                if snapshot.recentItemURLs.isEmpty {
                    Text("No Recent Items")
                } else {
                    ForEach(snapshot.recentItemURLs, id: \.self) { url in
                        Button(url.lastPathComponent) {
                            performFileCommand { $0.openExternalFile(url) }
                        }
                    }
                }
            }
        }

        CommandGroup(replacing: .saveItem) {
            SaveMenuItems(state: menuBarState.saveMenu)
        }

        // Export PR F: the system File-menu slot for writing formats the app does not open
        // (after Save, before Print). No shortcut; PR G adds Export as PDF… / Print… nearby.
        CommandGroup(after: .importExport) {
            Button("Export as HTML…") {
                commandTarget?.exportCurrentDocumentAsHTML()
            }
            .disabled(!snapshot.canExportHTML)
            .accessibilityIdentifier(ExportHTMLAccessibility.command)
            .accessibilityLabel("Export as HTML")

            Button("Export as PDF…") {
                commandTarget?.exportCurrentDocumentAsPDF()
            }
            .disabled(!snapshot.canExportHTML)
            .accessibilityIdentifier(ExportPDFAccessibility.command)
            .accessibilityLabel("Export as PDF")
        }

        // Replaces the system group, which also carried "Page Setup…" — accepted per D4;
        // the standard print panel covers paper changes.
        CommandGroup(replacing: .printItem) {
            Button("Print…") {
                commandTarget?.printCurrentDocument()
            }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(!snapshot.canExportHTML)
            .accessibilityIdentifier(ExportPDFAccessibility.printCommand)
            .accessibilityLabel("Print")
        }

        // In-document find (PR C). Claimed in the system Edit menu — not a separate
        // CommandMenu("Edit") — so key-equivalent dispatch is not swallowed by a
        // duplicated title (same rule as View / ⇧⌘P). Delivery is **responder-chain**
        // (`sendAction` → focused editor), matching Format and the F0 proof path.
        // Find-field focus falls back via `EditorFindCommandDelivery`. No Carbon.
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Find…") {
                EditorFindCommandDelivery.performShowFind()
            }
            .keyboardShortcut("f", modifiers: .command)
            .disabled(!snapshot.hasOpenDocument)

            // Replace PR H: no global shortcut — ⌥⌘F stays Format Table (project-reference.md §6.4).
            Button("Find and Replace…") {
                EditorFindCommandDelivery.performShowFindAndReplace()
            }
            .disabled(!snapshot.hasOpenDocument)

            Button("Find Next") {
                EditorFindCommandDelivery.performFindNext()
            }
            .keyboardShortcut("g", modifiers: .command)
            .disabled(!snapshot.hasOpenDocument)

            Button("Find Previous") {
                EditorFindCommandDelivery.performFindPrevious()
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(!snapshot.hasOpenDocument)

            Button("Use Selection for Find") {
                EditorFindCommandDelivery.performUseSelectionForFind()
            }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(!snapshot.hasOpenDocument)

            Button("Replace") {
                EditorFindCommandDelivery.performReplace()
            }
            .disabled(!snapshot.canReplace)

            Button("Replace All") {
                EditorFindCommandDelivery.performReplaceAll()
            }
            .disabled(!snapshot.canReplace)
        }

        // Placed inside the system-provided View menu (sidebar/toolbar commands live there).
        // A separate `CommandMenu("View")` duplicated that menu's title, and SwiftUI's
        // key-equivalent dispatch swallowed ⇧⌘P/⇧⌘F without firing their actions while two
        // top-level menus shared one title (menu clicks kept working; only shortcuts died).
        CommandGroup(after: .sidebar) {
            Divider()

            Button(snapshot.layoutModeCommandTitle) {
                commandTarget?.cycleLayoutMode()
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(!snapshot.hasOpenDocument)

            Button("Toggle Workspace Search") {
                PlainsongWorkspaceSearchKeyAction.performIfAvailable()
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(!snapshot.canUseWorkspaceSearch)

            Divider()

            ThemeMenus(preferences: preferences)
        }

        CommandMenu("Format") {
            formatButton("Bold", .format(.bold), key: "b", modifiers: .command)
            formatButton("Italic", .format(.italic), key: "i", modifiers: .command)
            formatButton(
                "Strikethrough",
                .format(.strikethrough),
                key: "x",
                modifiers: [.control, .command]
            )
            // Inline Code keeps the Format menu entry but no longer claims ⌘E —
            // Use Selection for Find adopts the macOS ⌘E convention (Decision Log).
            formatButtonWithoutShortcut("Inline Code", .format(.inlineCode))
            formatButton("Link", .format(.link), key: "k", modifiers: .command)
            formatButtonWithoutShortcut("Insert Inline Math", .format(.insertInlineMath))
            formatButtonWithoutShortcut("Insert Display Math", .format(.insertDisplayMath))

            Divider()

            formatButton("Heading 1", .format(.heading(level: 1)), key: "1", modifiers: .command)
            formatButton("Heading 2", .format(.heading(level: 2)), key: "2", modifiers: .command)
            formatButton("Heading 3", .format(.heading(level: 3)), key: "3", modifiers: .command)
            formatButton("Heading 4", .format(.heading(level: 4)), key: "4", modifiers: .command)
            formatButton("Heading 5", .format(.heading(level: 5)), key: "5", modifiers: .command)
            formatButton("Heading 6", .format(.heading(level: 6)), key: "6", modifiers: .command)
            formatButton("Paragraph", .format(.paragraph), key: "0", modifiers: .command)

            Divider()

            formatButton("Quote", .format(.quote), key: "q", modifiers: [.command, .shift])
            formatButton("Code Fence", .format(.codeFence), key: "k", modifiers: [.command, .shift])
            formatButton("Toggle Checkbox", .toggleCheckbox, key: "l", modifiers: .command)
            formatButton("Format Table", .formatTable, key: "f", modifiers: [.option, .command])

            Divider()

            LineBreakMenu(preferences: preferences, hasOpenDocument: snapshot.hasOpenDocument)
        }
    }

    private func formatButton(
        _ title: String,
        _ command: MarkdownEditCommand,
        key: KeyEquivalent,
        modifiers: SwiftUI.EventModifiers
    ) -> some View {
        Button(title) {
            EditorCommandDispatcher.perform(command)
        }
        .keyboardShortcut(key, modifiers: modifiers)
        .disabled(!snapshot.hasOpenDocument)
    }

    private func formatButtonWithoutShortcut(
        _ title: String,
        _ command: MarkdownEditCommand
    ) -> some View {
        Button(title) {
            EditorCommandDispatcher.perform(command)
        }
        .disabled(!snapshot.hasOpenDocument)
    }
}
