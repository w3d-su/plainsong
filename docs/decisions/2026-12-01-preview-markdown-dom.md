# Patch the changed range of a segmented Markdown preview

On December 1, 2026, we extended segmented rendering to the live DOM. Inserting a paragraph in the middle of a long article changed the alignment of later siblings in the whole-document patch. WebKit then parsed and compared unchanged blocks and highlighted code that was already on screen.

The renderer records the top-level node range of each ordinary Markdown segment. Each range after the first owns its leading newline. Adjacent renders can reuse a prefix and suffix when their compiled segments, allocated heading IDs and leading separators match. The bridge compares the new render with the one installed in the DOM, parses the intervening HTML in an inert document, applies the image policy and patches that range in place. If lines moved, it shifts the suffix's block and nested source anchors by the line delta. Task inputs are reconciled with their source state before the bridge publishes the new revision.

The ordinary path requires a sequence of root elements separated by single newlines. MDX, math, Mermaid, definitions, changes of image policy or workspace image context, and a DOM with an unexpected child count use the complete patch. This keeps the global formula slots, asynchronous diagram ordinals and image permissions under their existing owners.

Per-segment wrapper elements would simplify indexing but change the DOM exposed to CSS and HTML export. Keys based on source line numbers would change throughout the suffix after an insertion. The chosen ranges preserve both the existing DOM structure and unchanged highlighted elements.

Since the overhaul of 2027-01-01, MDX, math, Mermaid and definitions use ranges too. HTML that an MDX author wrote can parse into other nodes than its tree has: a `<div>` ends the `<p>` around it, and the newlines beside a dropped `<iframe>` become one node. Two such differences can cancel out in the count of the whole page. A segment with authored HTML therefore takes its node count from a parse of its own HTML, and the count stays with the cached segment.
