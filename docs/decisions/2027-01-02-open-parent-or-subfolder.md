# The shown document moves with a parent or subfolder open

Opening the parent folder or a subfolder of the open one failed with "Could Not Open Workspace" and
left an empty sidebar when the shown document lies in both. It happened with and without unsaved
text, and also for a file opened by URL inside the folder.

A document keeps the proof of which file it came from: the root authority of its folder, the path
below it, and the identity and digest of the version it was read from. Closing the old folder leaves
the shown document its proof, because the editor is still on screen. The reload of the new folder
then found a document at a path inside the new root whose proof named another root, and refused. That
check is right when another folder has taken the place of the old one. Here it also refused a folder
that is really the same.

Now the reload asks both authorities for the file. Each walks from its own retained folder without
following links. When both reach the same physical file, in the same state, at the same path, the
document moves:

- Its proof names the new root. The identity and digest stay those of the version it came from, so a
  change made outside the app still shows as one, and an undecided Reload / Keep Mine stays undecided.
- The image paste authority is replaced, because it compares whole folder chains.
- A disk read that is still running is started again. It would be refused when it ends, because it
  started at the old location.
- The document stays selected. Any other open still selects the first file.

The move happens in the part of the reload that cannot suspend, and a refused move puts the old proof
back. When both authorities find no file, the document stays on screen as a missing file, since its
text is the only copy. In every other case the open still fails as before. That includes a document
with an uncertain write, which belongs to the location it was started at.

With two windows nothing changes: a folder that overlaps one open in another window is still refused.

Alternatives:

- Treat the document as unrelated and show the first file. The unsaved text would leave the screen
  although its file is in the new sidebar, and choosing the file there would load a second document
  for it.
- Save the document, close it and read it again from the new folder. The save fails on a conflict the
  user has not decided, and the undo history is lost.
- Accept an equal path. A folder that replaced the old one has the same path, and the next Save would
  write into a file the document never came from.
