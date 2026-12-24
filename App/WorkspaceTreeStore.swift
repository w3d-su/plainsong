import Combine
import WorkspaceKit

/// One window's file tree, published on its own.
///
/// The folder is read again after every save, and the saved file gets a new row ID each time
/// because a save replaces the file. Only the Files navigator draws the tree, so
/// `WorkspaceFilesSidebar` observes this object. The Search navigator listens to it as well, to
/// learn that a folder read has ended. `WindowState.workspaceTree` reads and writes the tree
/// without publishing the window.
@MainActor
final class WorkspaceTreeStore: ObservableObject {
    @Published var tree: WorkspaceFileTree?
}
