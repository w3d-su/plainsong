# UTF-16 selection boundaries in Markdown editing

On an Apple silicon Mac, the two public `MarkdownEditing.apply` entry points returned edits that split `😀` in `前😀後`. Applying the edits to `NSMutableAttributedString` left unpaired UTF-16 units. Inserting a placeholder at offset 2, for example, decoded as `前�$x$�後`. The probe supplied the range programmatically. Ordinary mouse or keyboard selection was not observed producing it.

The comparison uses `c7190300` as the baseline. For inline math, display math, bold and paired parentheses, both public entry points agreed on every result. The three selections crossing the surrogate boundary for each command produced twelve malformed edits on the baseline. The candidate refused all twelve. Selecting the whole emoji produced identical, valid text for all four commands. The package tests also cover individual combining marks, selections after storage mutation and math's out-of-bounds clamping.

## Cost of validation

The Release core probe uses 65,536 repetitions of `abc茶😀é\n` and alternates `c7190300` and `eca8df8b` in eight rounds. Each timed sample makes 128 command calls at a fixed UTF-16 position. The table gives median nanoseconds per call after discarding the first sample of each group in each process. Each cell uses twelve warm samples per revision.

| Public input | Caret | Paired `(`, baseline → candidate | Plain `a` command, baseline → candidate |
| --- | --- | ---: | ---: |
| Mutable attributed string | Start | 129 → 120 | 99 → 93 |
| Mutable attributed string | Middle | 144 → 274 | 88 → 244 |
| Mutable attributed string | End | 113 → 141 | 80 → 110 |
| Swift string | Start | 94 → 127 | 71 → 94 |
| Swift string | Middle | 94 → 183 | 71 → 148 |
| Swift string | End | 102 → 179 | 80 → 143 |

The largest measured median increase was about 155 ns for an attributed-string caret in the middle. The plain `a` probe calls `.type` directly to measure a refused command. Normal typing filters this character before command dispatch.

These are **warm** timings. The probe reuses one string. On a fresh non-ASCII Swift string, looking up the first nonzero UTF-16 offset can build a document-sized index (O(n)); live attributed storage checks adjacent UTF-16 units directly. See the [cold and warm follow-up](2026-12-12-quote-caret-boundaries.md).

The output audit at `e560a2c7` found six existing cases in which Format Table changed the text correctly and restored the caret inside a supplementary scalar. For example, formatting `😀|x` above its delimiter row inserted a leading pipe and a space. The caret that was at offset 3 before `x` then split `😀`. Formatting now moves this caret to offset 4, after the emoji. The original 13,174 inputs missed quote carets that crossed a line break. The expanded replay also checks LF and CR quotes and rejects carets before the edited line, including within CRLF.

The frame budget is 16 ms from keystroke to screen. These measurements end at command return. The pull request records the separate hosted typing comparison and the status of the display gate.

The [raw samples and both public-API outputs](../evidence/2026-12-08-editor-scalar-boundaries/) are included. Rebuild both probes, verify all expected edits and collect fresh timing samples with the following command at this PR's checkout.

```sh
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock bash docs/evidence/2026-12-08-editor-scalar-boundaries/replay.sh
```
