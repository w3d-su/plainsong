import MarkdownCore

/// The leading part of a document that alone decides its frontmatter parse: a closed
/// block through the terminator of its closing fence line. While that part is unchanged,
/// an edit to the body cannot change the parse, so the panel does not scan and load the
/// YAML again on every keystroke.
enum IOSFrontmatterHead {
    /// UTF-16 length of the head, or `nil` when `text` has no closed block ending in a
    /// line terminator (absent, unclosed, or a closing fence that is the last line and
    /// could still be extended).
    static func length(of text: String, parse: FrontmatterParseResult) -> Int? {
        guard parse.hasFrontmatter, let body = Frontmatter.bodyStart(in: text), !body.needsLineEnding else {
            return nil
        }
        return body.utf16Offset
    }

    /// Both texts start with the same `length` UTF-16 units.
    static func isShared(_ length: Int, by old: String, and new: String) -> Bool {
        let lhs = old.utf16.prefix(length)
        let rhs = new.utf16.prefix(length)
        return lhs.count == length && lhs.elementsEqual(rhs)
    }
}
