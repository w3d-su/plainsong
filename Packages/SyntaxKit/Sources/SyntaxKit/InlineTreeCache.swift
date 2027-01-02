import Foundation
import MarkdownCore
import SwiftTreeSitter

/// Inline parses of the paragraphs the last visible analysis read. A keystroke changes one paragraph,
/// so the others need no second parse. Holds only what the last two analyses used.
struct InlineTreeCache {
    private struct Text: Hashable {
        let value: String

        /// `String ==` treats composed and decomposed letters as equal, but their offsets differ.
        static func == (lhs: Self, rhs: Self) -> Bool {
            ExactSourceText.matches(lhs.value, rhs.value)
        }

        /// Samples long texts, where Swift's own hash would normalize every character.
        func hash(into hasher: inout Hasher) {
            hasher.combine((value as NSString).hash)
        }
    }

    private var current: [Text: MutableTree] = [:], previous: [Text: MutableTree] = [:]

    mutating func beginAnalysis() {
        previous = current
        current = [:]
    }

    mutating func tree(for text: String, parsedBy parser: Parser) -> MutableTree? {
        let key = Text(value: text)
        guard let tree = current[key] ?? previous[key] ?? parser.parse(text) else { return nil }
        current[key] = tree
        return tree
    }
}
