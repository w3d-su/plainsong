# Preview line breaks: a display setting, with source conversion to follow

Plainsong gets a preference for how a single line ending inside a paragraph shows,
`PreviewLineBreaks` (`standard`, the default, or `preserve`), stored as
`Plainsong.settings.previewLineBreaks`. Settings › Preview › Line breaks and
Format ▸ Line Breaks edit it.

- **Standard Markdown** keeps CommonMark: a soft line break renders as a space.
- **Preserve Single Line Breaks** renders it as `<br>`, as GitHub comments and many
  writing apps do. This suits Chinese prose, where a space between lines is wrong and
  writers press Return once to start a new line.

It is display only. The Markdown source and the source editor never change, and neither
does WYSIWYG: it already shows each source line on its own line, as Typora's editing view
does. The setting reaches the live preview and HTML export, PDF export and Print, which
freeze it at invocation like the theme, so what is printed matches what was previewed.

The render message carries it (`lineBreaks`, protocol v9). In JavaScript, `remarkLineBreaks`
turns line endings left in mdast `text` nodes into `break` nodes. Only soft breaks leave a
line ending in a text node; code, inline code, math, raw HTML, frontmatter and MDX
expressions are other node types, so they keep theirs. MDX `<pre>` and `<code>` elements
hold text nodes, but they are code, and a `<br>` inside a `<pre>` would show every line
ending twice, so `remarkLineBreaks` skips them too. A block never spans two segments,
so segmented and whole renders stay equal (tested on both kitchen-sink fixtures). The
preserve pipelines are built on first use, so start-up with the default is unchanged.

Why: the owner proposed (2026-12-06) a line-break display setting plus one-click
conversion, keeping standard Markdown as the default. The owner chose, when asked:

1. The setting covers the preview and exports only, not WYSIWYG. Folding WYSIWYG's line
   endings into spaces would change TextKit projection, caret and IME behavior (§13), and
   Typora's own setting also leaves the editing view alone.
2. Converting soft breaks to hard breaks writes a trailing backslash (`\`), not two
   trailing spaces. CommonMark, GFM and MDX (Astro, Next.js, Hugo, Hexo) read it, it is
   visible, and trim-trailing-whitespace tools cannot delete it. Markdown.pl and kramdown
   (Jekyll's default) do not read it. Hard-to-soft conversion removes both forms.

The conversion commands (soft to hard, hard to soft, soft breaks to paragraphs, for the
selection or the whole document, with a preview and one Undo) change the source and come
in later PRs under §17 rule 2: first a MarkdownCore engine with tests, then the commands
in Format ▸ Line Breaks.

Alternatives: the `remark-breaks` package does the same transform. Rejected: a new npm
dependency (§17 rule 7) for a function shorter than its import. CSS
`white-space: pre-line` on paragraphs. Rejected: it also affects the newlines the HTML
serializer puts between block elements inside list items and block quotes, and exported
HTML would depend on the stylesheet. A per-document setting in frontmatter. Not built:
it would change the source to change a display, which the proposal ruled out. Typora's
split between an editing-view setting and a separate print/export setting. Not needed:
the editing view already keeps lines, so one setting covers what differs.
