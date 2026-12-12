# Line-break conversions find paragraphs with a conservative micromark-aligned line scanner in MarkdownCore

Format ▸ Line Breaks gets three source conversions: soft to hard (append `\`, the owner's
choice over two trailing spaces), hard to soft (remove a trailing `\` or the trailing
spaces of a two-or-more-space break) and soft breaks to paragraphs (a blank line at each
soft break, keeping `>` markers and list indentation). `LineBreakConverter` in MarkdownCore
plans them as minimal edits over a UTF-16 range or the whole document, which an editor
previews and applies as one change and one Undo step. Only line breaks between two lines of
one paragraph change; code, `$$` math, HTML blocks, tables, frontmatter, MDX ESM, JSX and
expression blocks, headings, thematic breaks, definitions and a paragraph's last line never
do.

Every edit must keep the preview's reading of the document apart from the breaks it
targets, so the engine has to know where paragraphs are the way the preview's parser does:
micromark through remark-parse 11, remark-gfm 4, remark-math 6 and remark-mdx 3. MarkdownCore
cannot use the tree-sitter grammars, since SyntaxKit depends on MarkdownCore (§17.3), and the
conversion must be synchronous and pure. So `MarkdownParagraphScanner` is a line-based
CommonMark 0.31 block scanner (containers, lazy lines, setext headings) that follows
micromark where it differs from commonmark.js: list interruption checked for every
container opened on a line, HTML type 7 only for a complete tag alone on its line, GFM
table header cell counts, MDX without indented code, JSX and expression flow only when
nothing but whitespace follows, ESM only at column 0.

Where the scanner cannot be sure what the preview parses, it does not guess. It stops
trusting its reading and reports no paragraph until both readings must agree again: at an
unindented line after a blank line, unless an uncertain line may have opened a block that
spans blank lines (a fence, `$$`, raw HTML types 1–5, or in MDX a tag, an expression or
ESM). Footnote definitions, a block start inside a table body, a lazy line before an HTML
type 7 tag and MDX tags or expressions left open inside a container all lose trust. Inside
paragraphs, `MarkdownInlineLineEndings` skips breaks inside code spans, math, raw HTML,
JSX, expressions and link brackets or destinations; the planner also skips a break where
the edit would change an emphasis delimiter's flanking, where a GFM literal autolink ends,
after an MDX `<`, or where the remaining text would start a block of its own. Skipped
breaks are reported with a reason (`LineBreakConversionSkip`), so the menu PR can say what
it left alone. The scanner may miss a paragraph; it never invents one.

The scanner was checked against the preview's own pipeline with randomized and realistic
generated documents (Markdown and MDX), asserting that every converted document parses the
same apart from the converted breaks. Thousands of documents showed no difference after the
fixes; on realistic documents the conversions reach about 82% of the soft breaks and 98% of
the hard breaks, the rest skipped by the rules above. Each case that once differed is a
regression in `LineBreakConversionDifferentialTests`.

Alternatives: parsing with the tree-sitter Markdown grammars through SyntaxKit (rejected:
MarkdownCore sits below SyntaxKit, and that grammar is not the preview's parser either, so
it would need the same checking); asking the preview's JavaScript pipeline for break positions (rejected:
asynchronous, needs WebKit and a loaded preview, and the editor must convert with the
preview hidden); following commonmark.js alone (rejected: micromark reads lists, HTML type
7, tables and MDX differently, and those differences changed documents in the differential
check); converting every line ending in a paragraph-looking run of lines without a block
scanner (rejected: lazy lines, list items and HTML blocks made it change code and
structure).
