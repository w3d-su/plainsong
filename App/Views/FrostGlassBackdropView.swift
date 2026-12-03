import AppKit
import SwiftUI

/// SwiftUI wrapper for the animated ASCII frosted-glass backdrop of the built-in
/// Frost Glass editor theme.
struct FrostGlassBackdropView: NSViewRepresentable {
    var isAnimationEnabled: Bool

    func makeNSView(context _: Context) -> FrostGlassBackdropNSView {
        FrostGlassBackdropNSView(isAnimationEnabled: isAnimationEnabled)
    }

    func updateNSView(_ view: FrostGlassBackdropNSView, context _: Context) {
        view.isAnimationEnabled = isAnimationEnabled
        view.recomputePauseState()
    }
}
