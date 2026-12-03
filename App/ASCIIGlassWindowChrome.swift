import Foundation

/// Window flags for the glass field, and the flags to put back when it leaves.
///
/// `showsGlass` keeps the first remembered snapshot so a later update does not
/// record the already-cleared window as the original.
struct ASCIIGlassWindowChrome: Equatable {
    var isOpaque: Bool
    var titlebarAppearsTransparent: Bool
    var hidesTitlebarSeparator: Bool

    static let glass = ASCIIGlassWindowChrome(
        isOpaque: false,
        titlebarAppearsTransparent: true,
        hidesTitlebarSeparator: true
    )

    static func transition(
        current: ASCIIGlassWindowChrome,
        remembered: ASCIIGlassWindowChrome?,
        showsGlass: Bool
    ) -> (chrome: ASCIIGlassWindowChrome, remembered: ASCIIGlassWindowChrome?) {
        if showsGlass {
            return (.glass, remembered ?? current)
        }
        if let remembered {
            return (remembered, nil)
        }
        return (current, nil)
    }
}
