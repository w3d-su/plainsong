# Percent-encode inserted image paths, and decode them once in the thumbnail

A dropped or pasted image wrote a line feed in its file name as a real line break inside angle
brackets. That is not a Markdown image: the preview showed text instead of a picture, and an
MDX document failed to parse. A file literally named `a%0Ab.png` was written as is, and the
preview, which decodes an image path once, looked for the name with a line feed. The WYSIWYG
thumbnail read the path as written. So `![](my%20photo.png)` had a preview and no thumbnail
for `my photo.png`, and a file literally named `a%20b.png` had a thumbnail and no preview.

`SmartPaste.imageInsertion` now encodes `%`, backslash, CR, LF and an `&` that would start a
character reference, and nothing else. Two file names never give the same Markdown, and the
preview needed no change.

- Encoding only the line break would make `a⏎b.png` and `a%0Ab.png` the same Markdown, so the
  percent sign is encoded too.
- A bare backslash is an escape before punctuation, so the preview asked for `a_b.png` instead
  of `a\_b.png`. Quoting it in angle brackets would lose the thumbnail, because the image
  region refuses them.
- Markdown decodes `&amp;`, `&copy;` and `&#10;` in a destination, so the preview asked for
  `R&D.png` when the file was `R&amp;D.png`. The semicolon is required: `R&D.png` keeps its
  spelling.

Pasted URLs do not pass through this step: they are already encoded. A pasted URL writes the
same `&` as `\&`, so the link opens the URL that was on the clipboard. `?a=1&b=2` and `&copy=2`
have no semicolon and stay as they are. This also applies to a URL copied from HTML source:
`?a=1&amp;b=2` now keeps its literal `&amp;`. Until now Markdown decoded it, which repaired
that URL by accident and changed every other URL that contains such text. The same URL pasted
without a selection already kept its `&amp;`.

The thumbnail loader asks `MarkdownImageSourcePath` for the decoded path first. Only when that
file is missing does it try the path as written, which keeps the thumbnail in documents that
name a literal `a%20b.png`. A folder or an unreadable file at the decoded path is not missing:
the thumbnail stays a placeholder, as the preview shows a broken image. Containment runs on
each path, and a decoded path outside the workspace ends the search. The scheme is still read
from the source as written. A file change at either path reloads the image. Decoding happens in
the loader and on a workspace change, never in the code that runs while typing.

Containment no longer trims whitespace from the path it is given. The loader trims the
Markdown source, and a decoded name may begin with a line feed.

Known limits:

- When both `a b.png` and `a%20b.png` exist, `![](a%20b.png)` now shows the first one in the
  thumbnail, as the preview always did.
- `![](a%0Ab.png)` can come from an older document that means the literal name. If the file
  with the line feed is gone and the literal one exists, the thumbnail shows the literal one.

Alternatives: refuse names with control characters and keep most backslashes bare. Smaller, but
it cancels a whole drop, gives up showing names with a line feed, and leaves `%` names wrong.
Accept angle brackets in the image region. Rejected: raw angle destinations are a recorded
decision (2026-07-10 in the archive). Encode without decoding in the loader. Rejected: it
would remove thumbnails that work today for names with a percent sign. Write `\&` in an image
path as well. Rejected: the thumbnail loader decodes percent escapes and nothing else. Encode
`&` as `%26` in a URL. Rejected: it changes the query. Keep decoding `&amp;` in a pasted URL.
Rejected: an exact paste is easier to predict than a repair that depends on the text.
