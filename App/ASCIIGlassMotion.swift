import Foundation

/// When the ASCII Glass field may move.
///
/// The backdrop is Core Animation only. This value is what pauses it: Reduce Motion,
/// Low Power Mode, or a window that is not on screen. Nothing here runs per keystroke.
struct ASCIIGlassMotion: Equatable {
    var userWantsAnimation: Bool
    var reduceMotion: Bool
    var lowPowerMode: Bool
    var windowOccluded: Bool

    var animates: Bool {
        userWantsAnimation && !reduceMotion && !lowPowerMode && !windowOccluded
    }
}
