# Exact entry inspection proves a literal spelling without listing a lookup-only parent

Seen on 2026-12-02 while seeding recovery data for the U3 auto-update gate (PR #326), in a
sandboxed Release build on macOS 27.0. Move to Trash on the open, clean `trashme.md` moved the
file to `~/.Trash`, then showed "The final location of .plainsong-trash-<uuid> could not be
proven (namespaceChanged)" and the banner "The Trash result for trashme.md is uncertain".
Quit was refused until Stop Tracking.

Cause: after the recycler reports the Trash URL, App captures the reported entry
(`prepareWorkspaceTrashCommittedRecovery`) and proves it (`provenReportedTrashLocation`)
with `WorkspaceNoFollowItemInspector.inspectExact`. That function listed the parent with
`readdir` to find a byte-equal spelling. `~/.Trash` permits lookup (`O_SEARCH`, `fstatat`)
but refuses listing: a sandboxed app gets `EPERM` from the `O_RDONLY` open, and so does any
process without Full Disk Access. The inspection threw `unreadable`, the capture failed, and
App installed the uncertain-Trash recovery. Every Trash from the sidebar took this path,
whether or not the file was open, for a workspace under `~/Documents` as under `/private/tmp`.
The hosted tests did not
see it because their fake recycler moves items into a listable folder.

A signed sandbox probe with the App's entitlements (a workspace under `~/Documents`, handed
over by LaunchServices) showed that every other step works on the real Trash: bookmark
creation and resolution with security scope, `O_SEARCH` capture of `~/.Trash`, the no-follow
identity lookup, and the pre-Trash item bookmark following the item there. Only the listing
failed.

What changed:

- `exactDirectoryEntry` lists the parent as before. When the listing open fails with
  `EACCES` or `EPERM`, it reads the stored name of the entry that the leaf looks up, with
  `getattrlistat(ATTR_CMN_NAME, FSOPT_NOFOLLOW)`, and accepts the entry only when those
  bytes equal the leaf. It reads the name before and after the identity lookup; a missing
  or equivalent-spelling entry is "no literal entry", as with a listing. Like the other
  anchored primitives it takes one path component only, and `.` and `..` are never a literal
  entry. The reply holds a `MAXPATHLEN` name, the size of `dirent.d_name`: `NAME_MAX * 3 + 1`
  bytes was too small, because the returned length pads the name to four bytes and a 765-byte
  name (255 three-byte characters, which APFS stores) reports 780.
- On APFS (macOS 27) the attribute is the stored spelling: lookups of `foo.md` and `FOO.MD`
  return `Foo.md`, the decomposed form of a precomposed name returns the precomposed bytes
  and the reverse, even after the variant spelling was looked up first. A hard link returns
  the name of the link the lookup reached, and `FSOPT_NOFOLLOW` names a symbolic link itself.
- Every caller keeps its exact-spelling contract, so App needs no change: the reported Trash
  capture, its proof, restart restoration and Check Again all go through `inspectExact`.
- Tests: `WorkspaceSingleFileAccessTests` inspects a literal file, a directory, a symbolic
  link, a precomposed name and a 765-byte name under a search-only (`0o300`) parent, and
  requires the decomposed, case-variant and absent spellings to be missing. For fresh entries
  it looks up the equivalent spelling first, requires it to reach the entry, and still finds
  no literal entry under it. It also requires the stored-name lookup to refuse a multi-component
  or absolute name. The hosted
  `testTrashCompletesWhenTrashDirectoryRefusesListing` trashes the open file into a
  search-only folder and requires no recovery, no prompt, and a permitted quit; without the
  change it fails the way the Release build did.

Residual: a filesystem whose `ATTR_CMN_NAME` echoes the looked-up spelling instead of the
stored one would let an equivalent spelling pass as literal in a parent that refuses listing.
Only APFS was measured. Listable parents, including every folder workspace, never take this
path.

Not changed here: the item reaches the Trash under its hidden staging name
(`.plainsong-trash-<uuid>`), so Finder's Trash does not show it and Put Back would restore
that name at the workspace root. That needs a different staging layout and is tracked
separately.

Alternatives:

- Prove Trash locations by identity alone (a no-follow lookup, no spelling check) in App.
  Rejected: it needs a Trash-only exemption threaded through capture, restoration and proof,
  and the expected-item bookmark is shared with the pending phase, where an equivalent
  source spelling must not count as the restored item.
- Ask for Full Disk Access or a temporary exception entitlement for `~/.Trash`. Rejected:
  the user would have to grant broad access for a sidebar action.
- Read the spelling from `F_GETPATH` on an opened descriptor. Rejected: opening a file for
  read in `~/.Trash` depends on the bookmark's scope, and the path comes from the name cache.
