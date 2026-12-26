import Combine

/// One window's workspace search state, published on its own.
///
/// A search changes state for every completed file, and an edit restarts an open query. Only the
/// Search navigator shows any of it, so only `WorkspaceSearchSidebar` observes this object.
/// `WindowState.workspaceSearchState` reads and writes it without publishing the window.
@MainActor
final class WorkspaceSearchStore: ObservableObject {
    @Published var state = WorkspaceSearchState()
}
