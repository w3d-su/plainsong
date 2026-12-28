import Combine

/// One window's workspace search state, published on its own.
///
/// A normal search changes state for every completed file. An edit-driven replacement stages its
/// events until a terminal state. Only the Search navigator shows any of it, so only
/// `WorkspaceSearchSidebar` observes this object.
/// `WindowState.workspaceSearchState` reads and writes it without publishing the window.
@MainActor
final class WorkspaceSearchStore: ObservableObject {
    @Published var state = WorkspaceSearchState()
}
