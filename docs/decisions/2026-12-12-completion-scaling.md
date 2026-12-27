# Completion metadata and request lifetime

On December 12, 2026 we kept the existing synchronous MarkdownCore query API and
the EditorKit background task. The coordinator now gives each request a distinct
identity. An item carries that identity, its original selection and a weak reference
to the view. Input, source replacement, binding changes and teardown invalidate it.
Writer authorization remains the last step before editing.

Comparing the caret and document length missed same-length replacements. Comparing
the entire document before every insertion would put source-sized work back on the
main thread. The coordinator already receives text and document transitions, so it
can reject stale items without holding a second source snapshot.

MarkdownCore scans the document for headings and MDX import bindings with the
existing fence and frontmatter scanner. WorkspaceKit supplies the file kind and
the cached workspace paths. A component query can also scan just the first 200
physical lines for imports while the workspace refresh is pending. This bound
limits import candidates. Locating line endings and checking an opening frontmatter
delimiter can still touch later bytes. A separate line splitter duplicated these
rules and allocated substrings for the entire document.

The engine keeps the best 50 suggestions in order. Binary insertion after ties
preserves input order. At this limit, shifting at most 49 entries avoids a second
sorting pass and keeps the comparison rules in one place. A full sort retained
every match. A heap would still need a final sort and explicit tie bookkeeping.

The preview and Swift each reserve assigned heading IDs and remember the next
suffix per base for one document pass. UTF-8 keys in Swift distinguish composed
and decomposed spellings, as JavaScript strings do. Reserving only the count of
each base would miss collisions with explicit suffixes. On 2026-12-22 the preview half
moved to [#407](https://github.com/w3d-su/plainsong/pull/407), which changes its
speed but not its IDs.

For plain heading text, use Foundation's locale-independent contextual lowercase
mapping. Swift's default `lowercased()` produced `οσ` for `ΟΣ` in the test
environment. The preview uses `ος`, which also affects the suffix of a later
literal `ος`. Match JavaScript whitespace by treating U+FEFF as a separator
and discarding U+0085. The preview remains authoritative for inline HTML,
links and other rendered heading content.
