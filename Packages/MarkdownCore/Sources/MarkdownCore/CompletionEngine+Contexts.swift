import Foundation

extension CompletionEngine {
    func destinationContext(
        in linePrefix: String,
        lineStart _: Int,
        cursor: Int
    ) -> DestinationContext? {
        guard let bracketParen = linePrefix.range(of: "](", options: .backwards) else {
            return nil
        }

        let beforeBracket = String(linePrefix[..<bracketParen.lowerBound])
        let query = String(linePrefix[bracketParen.upperBound...])
        guard !query.contains(where: { $0.isWhitespace || $0 == ")" }) else {
            return nil
        }

        let queryLength = MarkdownTextEditingSupport.utf16Length(query)
        let prefixesDotSlash = query.hasPrefix("./")
        let matchQuery = prefixesDotSlash ? String(query.dropFirst(2)) : query
        return DestinationContext(
            query: query,
            matchQuery: matchQuery,
            replacementRange: NSRange(location: cursor - queryLength, length: queryLength),
            prefixesDotSlash: prefixesDotSlash,
            isImage: isImageDestination(beforeBracket: beforeBracket)
        )
    }

    func isImageDestination(beforeBracket: String) -> Bool {
        guard let openBracket = beforeBracket.range(of: "[", options: .backwards) else {
            return false
        }
        guard openBracket.lowerBound > beforeBracket.startIndex else {
            return false
        }

        let previousIndex = beforeBracket.index(before: openBracket.lowerBound)
        return beforeBracket[previousIndex] == "!"
    }

    func emojiContext(
        in linePrefix: String,
        lineStart: Int,
        cursor: Int
    ) -> CompletionContext? {
        guard let colon = linePrefix.range(of: ":", options: .backwards) else {
            return nil
        }

        let query = String(linePrefix[colon.upperBound...])
        guard query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "+" }) else {
            return nil
        }

        let colonOffset = MarkdownTextEditingSupport.utf16Length(String(linePrefix[..<colon.lowerBound]))
        let location = lineStart + colonOffset
        return CompletionContext(
            query: query,
            replacementRange: NSRange(location: location, length: cursor - location)
        )
    }

    /// Whether typing `typed` at the end of `linePrefix` should open the fence language
    /// list: the line so far is a fence marker (``` or ~~~ after any indentation) and the
    /// character starts or extends its info string. The bare marker opens nothing, so
    /// Enter straight after typing ``` reaches the code fence helper instead of accepting
    /// a language nobody chose. Whitespace ends the info string's first word and a marker
    /// character lengthens the marker, so neither opens the list. Only the line's own text
    /// is read: whether the line sits inside an open fence is decided by `complete`, off
    /// the main actor.
    public static func typingExtendsFenceInfo(linePrefix: @autoclosure () -> String?, typed: String) -> Bool {
        guard typed.utf16.count == 1,
              typed != "`",
              typed != "~",
              !typed.contains(where: \.isWhitespace),
              let prefix = linePrefix()
        else {
            return false
        }

        return fenceInfoPrefix(in: prefix) != nil
    }

    /// The marker and info-string query of a line prefix that opens a fence, or nil when
    /// the prefix is not a marker followed by an info string without whitespace.
    static func fenceInfoPrefix(in linePrefix: String) -> FenceInfoPrefix? {
        let leadingWhitespace = MarkdownTextEditingSupport.leadingWhitespaceLength(in: linePrefix)
        let content = linePrefix[index(afterLeadingWhitespace: leadingWhitespace, in: linePrefix)...]
        guard content.hasPrefix("```") || content.hasPrefix("~~~") else { return nil }

        let query = String(content.dropFirst(FenceInfoPrefix.markerLength))
        guard !query.contains(where: \.isWhitespace) else { return nil }
        return FenceInfoPrefix(leadingWhitespace: leadingWhitespace, query: query)
    }

    func fenceInfoContext(
        in text: String,
        linePrefix: String,
        lineStart: Int,
        cursor: Int
    ) -> CompletionContext? {
        guard let prefix = Self.fenceInfoPrefix(in: linePrefix) else { return nil }

        // Inside an open fence this line is code or the closing fence, and a closing fence
        // takes no info string: accepting a language there would turn it into a new
        // opener and make the rest of the document code. Any indentation counts, as in the
        // Enter fence helper, so list-item fences are recognized too.
        guard MarkdownFenceScanner.openFence(
            in: text,
            before: lineStart,
            indentation: .anyWhitespace
        ) == nil else {
            return nil
        }

        let location = lineStart + prefix.leadingWhitespace + FenceInfoPrefix.markerLength
        return CompletionContext(
            query: prefix.query,
            replacementRange: NSRange(location: location, length: cursor - location)
        )
    }

    func frontmatterKeyContext(
        text: String,
        line: MarkdownLine,
        linePrefix: String,
        cursor: Int
    ) -> CompletionContext? {
        guard isInsideFrontmatter(text: text, cursor: cursor) else {
            return nil
        }

        let leadingWhitespace = MarkdownTextEditingSupport.leadingWhitespaceLength(in: linePrefix)
        let contentStart = Self.index(afterLeadingWhitespace: leadingWhitespace, in: linePrefix)
        let query = String(linePrefix[contentStart...])
        guard !query.contains(":"),
              query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" })
        else {
            return nil
        }

        let location = line.range.location + leadingWhitespace
        return CompletionContext(
            query: query,
            replacementRange: NSRange(location: location, length: cursor - location)
        )
    }

    /// Whether `cursor` lies on a content line of the leading YAML block, between its
    /// fence lines. The keys are YAML, so a TOML (`+++`) block gets none; neither does an
    /// unclosed opener, which the editor highlighting and the preview read as Markdown.
    func isInsideFrontmatter(text: String, cursor: Int) -> Bool {
        guard let frontmatter = MarkdownFenceScanner.frontmatter(in: text), frontmatter.format == .yaml else {
            return false
        }
        let content = frontmatter.contentRange
        return cursor >= content.location && cursor < NSMaxRange(content)
    }

    func componentContext(
        text: String,
        linePrefix: String,
        lineStart: Int,
        cursor: Int,
        workspace: CompletionWorkspace
    ) -> CompletionContext? {
        guard workspace.currentFileKind == .mdx,
              let openAngle = linePrefix.range(of: "<", options: .backwards),
              !isInsideFencedCodeBlock(text: text, cursor: cursor)
        else {
            return nil
        }

        let query = String(linePrefix[openAngle.upperBound...])
        guard !query.hasPrefix("/"),
              query.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." })
        else {
            return nil
        }

        let queryStart = MarkdownTextEditingSupport.utf16Length(String(linePrefix[..<openAngle.upperBound]))
        let location = lineStart + queryStart
        return CompletionContext(
            query: query,
            replacementRange: NSRange(location: location, length: cursor - location)
        )
    }

    /// `leadingWhitespace` counts UTF-16 units. A space followed by a combining scalar is
    /// one Character, so a Character offset would skip the scalar and leave it inside the
    /// replacement range but outside the query.
    static func index(afterLeadingWhitespace leadingWhitespace: Int, in linePrefix: String) -> String.Index {
        linePrefix.utf16.index(linePrefix.utf16.startIndex, offsetBy: leadingWhitespace)
    }

    func isInsideFencedCodeBlock(text: String, cursor: Int) -> Bool {
        MarkdownFenceScanner.openFence(in: text, before: cursor) != nil
    }

    func lineStartContext(
        line: MarkdownLine,
        linePrefix: String,
        cursor: Int
    ) -> CompletionContext? {
        let leadingWhitespace = MarkdownTextEditingSupport.leadingWhitespaceLength(in: linePrefix)
        let contentStart = Self.index(afterLeadingWhitespace: leadingWhitespace, in: linePrefix)
        let query = String(linePrefix[contentStart...])
        guard query.isEmpty || query.allSatisfy({ "#>-".contains($0) }) else {
            return nil
        }

        let location = line.range.location + leadingWhitespace
        return CompletionContext(
            query: query,
            replacementRange: NSRange(location: location, length: cursor - location)
        )
    }
}
