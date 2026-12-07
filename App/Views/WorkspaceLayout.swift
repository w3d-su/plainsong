import AppKit
import SwiftUI

enum WorkspaceLayout {
    // 260 keeps a useful text column; Split also reserves a divider and 260 for Preview.
    // These are the widths the inspector collapses to protect. They are not window floors:
    // a narrower window squeezes Source and Preview evenly instead of refusing the resize.
    static let editorMinimum: CGFloat = 260
    static let previewMinimum: CGFloat = 260

    static func contentMinimum(preview: Bool) -> CGFloat {
        editorMinimum + (preview ? 1 + previewMinimum : 0)
    }
}

extension View {
    /// A chrome row (jump bar, notice, Find bar, status bar) in a document column that can be
    /// narrower than the row's own minimum, since the window has no minimum size. The row
    /// takes at most the column's width, so it cannot widen the column's stack and push the
    /// panes off-center; overflow runs off the trailing edge, which the column clips.
    func columnRow() -> some View {
        frame(minWidth: 0, alignment: .leading)
    }

    @ViewBuilder func workspaceFrameProbe(_ name: String) -> some View {
        #if DEBUG
            background(WorkspaceFrameProbe(name: name))
        #else
            self
        #endif
    }
}

#if DEBUG
    private struct WorkspaceFrameProbe: NSViewRepresentable {
        let name: String
        func makeNSView(context _: Context) -> WorkspaceFrameProbeView {
            let view = WorkspaceFrameProbeView()
            view.identifier = NSUserInterfaceItemIdentifier("plainsong.layout.\(name)")
            return view
        }

        func updateNSView(_: WorkspaceFrameProbeView, context _: Context) {}
    }

    /// Debug-only frame marker. It must not participate in hit testing, or it can swallow
    /// the inspector handle's drag.
    private final class WorkspaceFrameProbeView: NSView {
        override func hitTest(_: NSPoint) -> NSView? {
            nil
        }
    }
#endif
