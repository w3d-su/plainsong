import Foundation
import MarkdownCore

extension NSRange {
    func clamped(toLength length: Int) -> NSRange {
        guard location != NSNotFound else { return NSRange(location: 0, length: 0) }
        return clipped(toUTF16Length: length)
    }
}
