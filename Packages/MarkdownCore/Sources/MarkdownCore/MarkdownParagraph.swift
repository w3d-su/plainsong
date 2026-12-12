import Foundation

/// A block container a paragraph sits in.
enum MarkdownBlockContainer: Equatable {
    case blockQuote
    /// A list item whose content starts `contentIndent` columns past its parent's content.
    case listItem(contentIndent: Int)

    /// What a continuation line writes for this container: `> ` for a block quote and
    /// the content indentation for a list item.
    var continuationPrefix: String {
        switch self {
        case .blockQuote:
            "> "
        case let .listItem(contentIndent):
            String(repeating: " ", count: contentIndent)
        }
    }
}

/// One source line of a paragraph, in UTF-16 offsets of the source.
struct MarkdownParagraphLine: Equatable {
    let start: Int
    /// The first unit of paragraph text: past the container prefix and indentation.
    let contentStart: Int
    /// The end of the line, before its terminator.
    let end: Int
    /// After the line's terminator; equal to `end` on the source's last line.
    let terminatorEnd: Int
    /// The line continues the paragraph without some of its containers' markers.
    let isLazy: Bool
    /// The text before `contentStart` still works in front of a new paragraph: the line
    /// matched every container, its text is indented less than four columns past them,
    /// and nothing before it is a tab.
    let keepsPrefix: Bool
}

/// A paragraph the scanner found, with the containers it sits in, outermost first.
struct MarkdownParagraph: Equatable {
    let lines: [MarkdownParagraphLine]
    let containers: [MarkdownBlockContainer]

    /// What a line of this paragraph writes before its text when it must state every
    /// container, as a lazy line moved below a new blank line does.
    var continuationPrefix: String {
        containers.map(\.continuationPrefix).joined()
    }

    /// A blank line inside this paragraph's containers: the continuation prefix without
    /// its trailing spaces (`>` in a block quote, nothing in a list item).
    var blankLinePrefix: String {
        var prefix = continuationPrefix
        while prefix.last == " " {
            prefix.removeLast()
        }
        return prefix
    }
}

extension MarkdownParagraphScanner {
    /// The leaf block a line continues, if any.
    enum OpenLeaf: Equatable {
        case none
        case paragraph
        case fence(marker: UInt16, length: Int)
        case indentedCode
        case html(MarkdownHTMLBlockEnd)
        case mdx(MarkdownMDXBalance)
        case table
    }

    /// One line of the source, in UTF-16 offsets: its text runs to `end` and its line
    /// terminator to `terminatorEnd`.
    struct SourceLine {
        let start: Int
        let end: Int
        let terminatorEnd: Int
    }
}
