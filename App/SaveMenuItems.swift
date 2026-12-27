import Combine
import SwiftUI

/// File ▸ Save and Save As… enablement, kept out of `MenuBarSnapshot`.
///
/// Save is disabled while the editor holds an input-method composition, so typing Zhuyin turns
/// it off and on again for every phrase, and every change of that snapshot rebuilds the menu bar.
struct SaveMenuSnapshot: Equatable {
    var canSave: Bool
    /// File ▸ Save As…: Save's eligibility, or a missing-file prompt for the shown document.
    var canSaveAs: Bool

    @MainActor
    init(appState: AppState?) {
        canSave = appState?.canSave ?? false
        canSaveAs = appState?.canSaveAs ?? false
    }
}

/// `MenuBarState` owns this and updates it in the same pass as its own snapshot, so both follow
/// the same key window.
@MainActor
final class SaveMenuState: ObservableObject {
    @Published private(set) var snapshot: SaveMenuSnapshot

    init(appState: AppState?) {
        snapshot = SaveMenuSnapshot(appState: appState)
    }

    func update(from appState: AppState?) {
        let next = SaveMenuSnapshot(appState: appState)
        if next != snapshot {
            snapshot = next
        }
    }
}

/// File ▸ Save and Save As….
///
/// Its own observed view, like `ThemeMenus`, so a composition refreshes these two items while
/// the rest of the menu keeps observing only `MenuBarState`.
struct SaveMenuItems: View {
    @ObservedObject var state: SaveMenuState

    private var commandTarget: AppState? {
        KeyWindowRouter.shared.menuTarget(defaultFacade: nil)
    }

    var body: some View {
        Button("Save") {
            commandTarget?.save()
        }
        .keyboardShortcut("s", modifiers: .command)
        .disabled(!state.snapshot.canSave)

        Button("Save As…") {
            commandTarget?.saveAs()
        }
        .keyboardShortcut("s", modifiers: [.command, .shift])
        .disabled(!state.snapshot.canSaveAs)
    }
}
