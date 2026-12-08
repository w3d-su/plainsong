# UTF-16 selection boundaries in Markdown editing

On an Apple silicon Mac, the two public `MarkdownEditing.apply` entry points returned edits that split `😀` in `前😀後`. Applying the edits to `NSMutableAttributedString` left unpaired UTF-16 units. Inserting a placeholder at offset 2, for example, decoded as `前�$x$�後`. The probe supplied the range programmatically. Ordinary mouse or keyboard selection was not observed producing it.

The comparison uses `c7190300` as the baseline. For inline math, display math, bold and paired parentheses, both public entry points agreed on every result. The three selections crossing the surrogate boundary for each command produced twelve malformed edits on the baseline. The candidate refused all twelve. Selecting the whole emoji produced identical, valid text for all four commands. The package tests also cover individual combining marks, selections after storage mutation and math's out-of-bounds clamping.

## Cost of validation

The Release core probe uses 65,536 repetitions of `abc茶😀é\n` and alternates baseline and candidate in eight rounds. Each timed sample makes 128 command calls at a fixed UTF-16 position. The table gives median nanoseconds per call after discarding the first sample of each group in each process. Each cell uses twelve warm samples per revision.

| Public input | Caret | Paired `(`, baseline → candidate | Plain `a` command, baseline → candidate |
| --- | --- | ---: | ---: |
| Mutable attributed string | Start | 101 → 82 | 78 → 60 |
| Mutable attributed string | Middle | 96 → 202 | 75 → 177 |
| Mutable attributed string | End | 97 → 104 | 76 → 81 |
| Swift string | Start | 88 → 91 | 66 → 69 |
| Swift string | Middle | 88 → 136 | 66 → 109 |
| Swift string | End | 96 → 172 | 74 → 137 |

The largest measured median increase was about 106 ns for an attributed-string caret in the middle. The plain `a` probe calls `.type` directly to measure a refused command. Normal typing filters this character before command dispatch.

The frame budget is 16 ms from keystroke to screen. These measurements end at command return. The pull request records the separate hosted typing comparison and the status of the display gate.

The [raw samples and both public-API outputs](../evidence/2026-12-08-editor-scalar-boundaries/) are included. Rebuild both probes, verify all expected edits and collect fresh timing samples with the following command at this PR's checkout.

```sh
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock bash docs/evidence/2026-12-08-editor-scalar-boundaries/replay.sh
```
