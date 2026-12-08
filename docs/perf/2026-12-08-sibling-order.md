# Natural ordering of sidebar siblings

Building the Files tree used to prepare a natural sort key from each full path. A non-ASCII ancestor sent every comparison under it through Foundation, including for ASCII names. On a Release build at `e9eb49d3`, 1,683 of 1,763 sampled stacks in the macOS tree adapter were in sibling sorting while repeatedly rebuilding the same nested snapshot.

Siblings already share a byte-identical normalized parent. The builder now prepares its short-digit ASCII key from the leaf when the original path has the expected byte length. Repeated separators and trailing slashes can change raw path order within a group. Such spellings, non-ASCII leaves and long numeric runs use the full-path comparator. Comparing Unicode leaves alone changed the order of a name beginning with a combining accent relative to Greek sigma.

## Release measurements

The nested directory contained 2,000 Markdown files under `media/東京/<number>/part`. Each cell is the median of 16 warm samples from four processes per version. Previous-tree state was empty.

| Workload | Main (ms) | Candidate (ms) |
| --- | ---: | ---: |
| Build an all-files tree from the nested snapshot | 80.97 | 4.40 |
| Build the default tree from the nested snapshot | 80.35 | 4.70 |
| Scan disk and build the nested all-files tree | 131.14 | 54.34 |
| Scan disk and build the nested default tree | 131.63 | 54.56 |
| Scan disk and build a flat all-files tree | 37.32 | 37.22 |
| Scan disk and build a website's all-files tree | 50.33 | 50.71 |

Eight of 16 tree-only workloads had higher candidate medians, including long numbers and irregular spellings. The largest increase was 0.49 ms. A prototype that removed ASCII keys and compared sibling names through Foundation took 48.02 ms on the flat all-files snapshot versus 2.90 ms on main. A raw-path prototype using a general subsequence search took 27.66 ms to build the nested all-files tree.

Across 14 filesystem cases and 90 synthetic cases, all 32,740 compared output nodes matched byte for byte, including order, identity and sidecar or mutation information. The synthetic cases included duplicate identities, shuffled rows, canonical equivalents, leading combining marks, numeric ties, long digit runs and repeated separators.

The following independent Release replay rebuilds both revisions, times permuted ASCII filenames under ASCII and Unicode parents and checks every resulting snapshot index. The script prints nanoseconds and retains the package logs in the reported temporary directory.

```sh
bash docs/evidence/2026-12-08-sibling-order/replay.sh
```
