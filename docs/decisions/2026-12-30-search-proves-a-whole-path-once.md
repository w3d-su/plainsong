# Workspace search proves a whole path once

A search over 2,000 small files spent nearly all its time in system calls, whatever the query.
Planning resolved every file as if it were an alias. Reading then opened each folder on the way
to the file and proved the root and the whole folder chain again around every step.

That chain exists for writes. A write must publish through the exact parent folder it validated,
so it has to hold that folder open. A search only publishes bytes it has already read. What matters
is whether, after the last byte, the path the user sees still leads to the file those bytes came
from. Opening the file by its whole path and then looking up two paths answers that:

- The file is opened from the retained root descriptor with `O_NOFOLLOW_ANY`. The kernel refuses
  the open if any component is a symlink.
- After the read, `fstatat` with `AT_SYMLINK_NOFOLLOW_ANY` must report the same file, with the size,
  modification time and change time sampled before the read.
- A second `fstatat` must find the captured root folder at its captured spelling.
- If the open fails, search classifies its saved `errno` and rechecks only the root. A lookup of
  the failed path with `AT_SYMLINK_NOFOLLOW` would still follow a substituted intermediate link.

So the bytes always come from a file inside the captured folder that its path still names, with no
symlink on the way. The reader with test hooks and the production reader run the same code, so the
race tests exercise what ships. `WorkspaceSearchWholePathReadTests` and
`WorkspaceSearchWholePathRaceTests` compare the new functions with the chain across many kinds of
path and for a change at each step, and list every outcome that differs.

Planning now asks the kernel for each file's type and full path without opening it. If the full
path is the one planning already has, there is no alias to resolve. Otherwise search resolves
the alias through `canonicalizedLocation` and proves the resulting path with the whole-path
validator. If alias resolution fails, the diagnostic lookup uses `AT_SYMLINK_NOFOLLOW_ANY`
to distinguish a dangling link from a missing entry without traversing a substituted link.
The fast check keeps two hard links to one file apart. When both were resolved
at the same time, `canonicalizedLocation` could return the other link's name, and one of the
two files could drop out of the results.

Search asks the retained descriptor for the current root name once per plan. On a case-insensitive
volume, both the captured and current spellings must still identify the captured directory without
links before planning can use a changed prefix. This lets the fast check and alias resolution
recover the stored relative path before ignore rules and deduplication. Reads and results keep
the original root authority.

The app passes each dirty session’s retained location and identity with its text. Planning uses
the same lookup for a candidate and its overlay, including when an alias sorts first. An overlay
whose target is absent from the snapshot uses the same resolver. The reader validates the
physical file against the retained identity before matching. A failed proof skips that file
without searching either text. Saving, completion and opening results keep their existing checks.

What differs from before:

- Planning no longer opens a file, so it cannot see that the file is unreadable. The read reports
  that, with the same reason, and counts it as an attempted disk read. A file that is both
  unreadable and named by an ignore rule is now counted as ignored rather than skipped as
  unreadable.
- The path is what counts, not the folders it passed through. If a folder is swapped during a read
  for another one that holds a hard link to the same file, the read now succeeds.
- A case-only root rename on a case-insensitive volume can be handled on the next search with
  the same snapshot. An already planned read can also succeed. An additional rename while
  resolving aliases can still cause a skip. The app cannot open those results until it has
  reloaded the folder under its new name.
- A file inside a folder that may be searched but not listed (mode `0111`) is now read. The chain
  needed to open the folder itself, and the app still does when it opens a result, so opening this
  one fails. The scanner cannot list such a folder, so this takes a snapshot from before the
  permission changed.
- When a folder or the root is moved or replaced in the middle of a search, the skip reason can be
  a different one of "disappeared", "symlink escape" and "unreadable". The file is skipped either
  way.
- If the root folder itself becomes a symlink to its own old location during a search, the reads
  now fail. The chain reopened the root with a trailing slash, which follows that symlink.
- `WorkspaceSearchDiskFileReader` no longer reads a relative path of 1,024 bytes or more. Planning
  never accepted one, and nothing outside search uses this reader.

The [original measurements](../perf/2026-12-30-workspace-search-file-access.md) predate the
shared overlay proof. The 2,000-file comparison used optimized Debug. For a fresh Release
comparison, use the same generated project and a separate DerivedData directory per revision.
Run the following from each checkout after project generation, with the shared build lock.
Compare the same probes and retain their counts, samples and revision. This measures search
only.

```sh
dd_root=$(mktemp -d /private/tmp/plainsong-search-release.XXXXXXXX)
"$HOME/.local/bin/dev-space" run -- xcodebuild -project Plainsong.xcodeproj -scheme Plainsong \
  -configuration Release -onlyUsePackageVersionsFromResolvedFile -derivedDataPath "$dd_root" \
  ENABLE_TESTABILITY=YES -only-testing:PerformanceTests build-for-testing
"$HOME/.local/bin/dev-space" run -- xcodebuild -project Plainsong.xcodeproj -scheme Plainsong \
  -configuration Release -onlyUsePackageVersionsFromResolvedFile -derivedDataPath "$dd_root" \
  ENABLE_TESTABILITY=YES -only-testing:PerformanceTests/WorkspaceSearchPerformanceTests test-without-building
```

Alternatives:

- **Ask for read permission while planning** (`ATTR_CMN_USERACCESS`, `faccessat` or an open). On
  macOS this check costs about 10 µs per file against 1 µs for the lookup, and four threads do not
  make it faster. The open that follows repeats it.
- **Skip the proof after the read.** It would save two calls per file, but a search running while a
  folder is moved could publish text from the old location.
- **Cache file contents or an index between searches.** Every search must see the files as they are
  now, and an index needs its own invalidation and memory rules. Reading the files again is fast
  enough.
- **Use whole-path validation for every caller.** Saving, completion and image placement keep
  the descriptor chain. Only search requests whole-path validation of an alias target.
