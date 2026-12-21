import AppKit
import EditorKit
import MarkdownCore
import SwiftUI

/// App menu commands (File additions, Save, View, Format).
///
/// Enablement and labels observe `MenuBarState` — a deduplicated post-mutation snapshot —
/// instead of the high-churn `AppState`, so items revalidate reliably (the launch-time menu
/// build can no longer freeze its initial disabled states) without rebuilding the menu on
/// every search or statistics publish. Actions still call straight into `AppState` /
/// `EditorCommandDispatcher`; only what the menu *displays* routes through the snapshot.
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

    /// The new scene takes the app-owned façade when no window shows it, else a new façade.
    private func openNewWindow() {
        WorkspaceSceneReopener.shared.installOpenScene(openWorkspaceScene)
        guard let registry = WorkspaceSceneReopener.shared.knownOwner?.registry else {
            openWorkspaceScene()
            return
        }
        WorkspaceWindowRequests.shared.openNewWindow(on: registry, opener: openWorkspaceScene)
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

            // WD3: ⌘N stays New File; New Window opens an empty window (§6.1).
            Button("New Window") {
                openNewWindow()
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])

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
                            performFileCommand { $0.routeOpen(url) }
                        }
                    }
                }
            }
        }

        CommandGroup(replacing: .saveItem) {
            // Replacing `.saveItem` also removed the system Close item, so ⌘W closed nothing.
            // Like that item, Close reaches the key window through the responder chain: a
            // workspace window runs its close lifecycle (§6.2), and Settings simply closes.
            Button("Close") {
                NSApp.sendAction(#selector(NSWindow.performClose(_:)), to: nil, from: nil)
            }
            .keyboardShortcut("w", modifiers: .command)

            Button("Save") {
                commandTarget?.save()
            }
            .keyboardShortcut("s", modifiers: .command)
            .disabled(!snapshot.canSave)

            Button("Save As…") {
                commandTarget?.saveAs()
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(!snapshot.canSaveAs)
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
        modifiers: EventModifiers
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
