import AppKit
import SwiftUI

extension MarkdownTextView {
    /// The editor takes exactly the size its pane proposes and reads nothing from its text,
    /// so its size never follows content (R17). The workspace window has no minimum size:
    /// without this, SwiftUI's default sizing on macOS 15 kept the scroll view at an
    /// earlier, taller height when the window shrank, pushing Preview and the status bar
    /// out of the window. An unspecified dimension (an ideal-size query) keeps the default.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView _: NSScrollView, context _: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}
