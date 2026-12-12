import Foundation
import MarkdownCore

/// Reuses the inspector's frontmatter parse while only the document body changes.
@MainActor
final class FrontmatterParseMemo {
    private var prefix: String?
    private(set) var result = FrontmatterParseResult(block: nil)
    /// Number of `Frontmatter.parse` calls made (tests).
    private(set) var parseCount = 0

    /// Returns `true` when the result changed.
    @discardableResult
    func update(text: String) -> Bool {
        let determiningPrefix = Frontmatter.determiningPrefix(of: text)
        if let prefix, ExactSourceText.matches(prefix, determiningPrefix) {
            return false
        }
        prefix = determiningPrefix
        parseCount += 1
        let newResult = Frontmatter.parse(determiningPrefix)
        guard newResult != result || !ExactSourceText.matches(
            newResult.block?.rawYAML ?? "", result.block?.rawYAML ?? ""
        ) else { return false }
        result = newResult
        return true
    }
}
