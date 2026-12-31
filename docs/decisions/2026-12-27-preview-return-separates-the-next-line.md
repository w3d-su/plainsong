# Return in the preview keeps the next line's text out of the new paragraph

A heading ends with its line, so another block can start on the next line with no blank line
between: `# Title` and `Body` under it are a heading and a paragraph. Return in the heading
makes a paragraph of the text after the caret, and Markdown would read `Body` as its second
line. The page showed two paragraphs where the source had one. Deleting the new paragraph
then deleted `Body` as well, which the page still showed.

Return now writes a blank line after the new paragraph when the next line has text. The
same holds for the first text of the empty paragraph after a heading, and of the one that
leaving a list makes: a line of dashes under the list would make that paragraph a heading.
Where the line after is blank, or there is none, nothing is added.

The blank line is written without looking at what the next line is. The page plans typing in
a scope that ends at the next line, so that a key does not parse the block after it, and
reading a table of 1,000 rows there made one Return take half a second. A next line that
could not go on with the paragraph, such as another heading, gets a blank line it does not
need, which shows the same.

Joining the paragraph to the heading again, with Backspace at its start, or deleting it
leaves that blank line in the source. ⌘Z takes it back with the Return.

As a second guard, deleting the last character of a block removes the block only when its
text in the source is the text the page showed.

Alternatives:

- **Refuse Return there.** Nothing would be lost, but a heading directly over its text is
  common, and the key would do nothing without a reason the writer can see.
- **Show the merged paragraph.** The page would show what the source says, but Return would
  pull text into the new paragraph that the writer had not touched.
- **Always write a blank line after the paragraph.** It would add a second blank line in
  most documents.
- **Only guard the deletion.** The page would still show two paragraphs for one until the
  next render, and typing in one would write into the other's block.
