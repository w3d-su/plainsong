# Workspace snapshot projection

On a captured snapshot with 32,000 ordinary text files and one Markdown file, building the default sidebar tree took 3.372 ms on `e9eb49d3` and 0.025 ms after this change (135×). The public entry point is `WorkspaceFileTree.reconcile`. The timer starts after scanning the directory and constructing the input snapshot.

| Release workload | Baseline median (ms) | Candidate median (ms) |
| --- | ---: | ---: |
| 32,000 text files and one Markdown file, default filter | 3.372 | 0.025 |
| Same snapshot, default filter with previous selection and expansion state | 3.444 | 0.026 |
| Same snapshot, show all with previous state | 23.464 | 21.244 |
| 2,000 directories of source files and one visible README | 0.472 | 0.144 |
| 2,000 shuffled Markdown files, default filter | 2.977 | 2.852 |
| One Markdown file, default filter | 0.00179 | 0.00192 |

Each median uses five warm calls in each of four fresh processes. The three builds rotated first position across the 32 workload combinations. For the 32,000-file default-filter case, median process peak RSS at the final sample fell from 18.56 to 12.00 MiB. This peak includes the fixture and the Swift process. It does not measure application RSS.

The adapter reads each entry's kind by its original position before copying the fields needed for the tree. The default filter keeps directories so WorkspaceCore can decide which ancestors to show. The show-all path maps all entries. Each returned node takes its physical mutation expectation from its original snapshot position. Across 32 input combinations, the two revisions produced byte-identical output for 103,258 nodes, including raw UTF-8 spellings, sibling order, IDs, dates, expectations and window selection and expansion state.

The [focused Release probe](../evidence/2026-12-08-workspace-snapshot-projection/) measures the captured 32,001-entry snapshot in both filter modes. A second case creates a real directory with 2,001 files and reports directory scan time, tree construction time and the combined duration. Run the following command from the PR checkout. The printed directory retains both pinned builds and logs from four alternating test processes.

```sh
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock bash docs/evidence/2026-12-08-workspace-snapshot-projection/replay.sh
```
