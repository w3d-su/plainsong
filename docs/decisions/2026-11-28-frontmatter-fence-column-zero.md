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

Tree-sitter also accepts opening fences with one to three leading spaces. SyntaxKit
prefixes that input with a blank line before parsing and maps tokens and folds back to
their original UTF-16 offsets. Full-document and viewport parses therefore give those
lines the same Markdown interpretation.

Allowing indented YAML fences in the inspector would let it rewrite text that the
preview renders as document content.
