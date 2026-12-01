# Frontmatter fences start at column zero

`MarkdownFenceScanner` accepted leading spaces or tabs before YAML (`---`) and TOML
(`+++`) fences. The inspector requires either marker to start its line. The preview
recognizes YAML frontmatter and applies the same column rule to `---`. An indented
YAML opener could therefore hide ordinary Markdown headings in the editor while the
preview rendered them.

The editor scanner requires the opening marker at the first character of the document.
The first later line starting with the same marker closes the block. Both delimiters
allow trailing spaces or tabs. A marker indented inside a valid block belongs to its
contents. When the only candidate closer is indented, the scanner treats the document
as Markdown and can still find code fences for highlighting, Enter and completion.

Tree-sitter can also accept indented opening fences, including deep runs of spaces or
tabs. SyntaxKit prefixes that input with a blank line and maps tokens and folds back to
their original UTF-16 offsets. When the source retains a leading U+FEFF before the
indentation, that character supplies the space for the synthetic newline in the parser
input. Tree-sitter requires a line ending after the closing marker. At EOF, SyntaxKit
checks the final line for the opening marker before asking the scanner whether it closes
the block. For a match, SyntaxKit supplies a newline and emits the original highlight range.

Allowing indented YAML fences in the inspector would let it rewrite text that the
preview renders as document content.

Tree-sitter's lexer and micromark both skip a U+FEFF at the start of the document, so a
retained one before a column-zero opener left the scanner alone in reading the block as
Markdown: a viewport inside it highlighted a Setext heading or an open code fence while
the full parse highlighted frontmatter. The scanner now skips one leading U+FEFF before
the opening marker, and the EOF check looks past it. The inspector still assumes a
document without one, because `String(data:encoding:)` drops it on read (agent.md §10).

Only `---` blocks get YAML key tokens. A `+++` block holds TOML, where the YAML grammar
reads `note = "a: b"` as a mapping key.
