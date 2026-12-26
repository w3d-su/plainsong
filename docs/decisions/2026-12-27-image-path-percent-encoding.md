# Percent-encode inserted image paths, and decode them once in the thumbnail

A dropped or pasted image wrote a line feed in its file name as `%0A` and left a literal
`%0A` alone, so `a⏎b.png` and `a%0Ab.png` produced the same Markdown. The preview decodes an
image path once and the WYSIWYG thumbnail read it as written, so each showed the wrong picture
for one of the two. The same disagreement already gave `my%20photo.png` a preview and no
thumbnail, and gave a file literally named `a%20b.png` a thumbnail and no preview. A backslash
put the path in angle brackets, which the image region refuses, so that thumbnail was lost.

`SmartPaste.imageInsertion` now encodes `%`, backslash, CR and LF, and nothing else. Two file
names never give the same Markdown, and the preview needed no change. Pasted URLs do not pass
through this step: they are already encoded.

The thumbnail loader asks `MarkdownImageSourcePath` for the decoded path first. Only when that
file is missing does it try the path as written, which keeps the thumbnail in documents that
name a literal `a%20b.png`. Containment runs on each path, and a decoded path outside the
workspace ends the search. The scheme is still read from the source as written. A file change
at either path reloads the image. Decoding happens in the loader and on a workspace change,
never in the code that runs while typing.

Containment no longer trims whitespace from the path it is given. The loader trims the
Markdown source, and a decoded name may begin with a line feed.

Known limits:

- When both `a b.png` and `a%20b.png` exist, `![](a%20b.png)` now shows the first one in the
  thumbnail, as the preview always did.
- `![](a%0Ab.png)` can come from an older document that means the literal name. If the file
  with the line feed is gone and the literal one exists, the thumbnail shows the literal one.

Alternatives: refuse names with control characters and keep most backslashes bare. Smaller, but
it cancels a whole drop, removes a line-feed preview that works, and leaves `%` names wrong.
Accept angle brackets in the image region. Rejected: raw angle destinations are a recorded
decision (2026-07-10 in the archive). Encode without decoding in the loader. Rejected: it
would remove thumbnails that work today for names with a percent sign.
