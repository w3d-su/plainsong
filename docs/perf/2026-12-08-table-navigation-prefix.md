# Tab navigation in large Markdown tables

On an 8,192-row ASCII table, Shift-Tab in the last row took 6.656 ms on `e9eb49d3` and 0.130 ms with this change. Both versions selected the same cell. The core timer starts at `MarkdownEditing.apply` and ends when it returns the proposed edit. The release gate measures physical keystroke to screen and remains open.

| Native text storage workload | Baseline median (ms) | Candidate median (ms) |
| --- | ---: | ---: |
| 4 rows, last-row Tab, 250 calls per batch | 0.00708 | 0.00600 |
| 4 rows, last-row Shift-Tab, 250 calls per batch | 0.00712 | 0.00604 |
| 8,192 rows of distinct text and numbers, last-row Shift-Tab | 8.405 | 0.182 |
| 8,192 rows with escaped pipes, last-row Shift-Tab | 7.814 | 0.207 |
| 8,192 delimiter-shaped rows in the body | 6.777 | 0.014 |
| 200 rows wider than 4,096 UTF-16 units | 16.211 | 2.643 |
| 8,192 pairs of rows whose widths do not match, command declined | 9.967 | 9.935 |

The macOS Release probes alternated baseline and candidate in eight processes, in the order A B B A B A A B. The general table probe took three samples in each process for each combination of shape, position, direction and public input. The wide-row and delimiter probes took five. The short-table probe discarded the first batch in each process. Each value measures the median within its workload.

In a Release AppKit editor window, the probe sent Tab or Shift-Tab through the text view, checked the cell selection and called `displayIfNeeded`. Each row, direction and revision had 40 samples after warmup. At the last row of an 8,192-row table, median time through the display call fell from 7.308 to 0.501 ms for Tab and from 7.188 to 0.502 ms for Shift-Tab. On a four-row table, last-row Tab took 0.293 to 0.297 ms, with p95 increasing from 0.414 to 0.541 ms. Last-row Shift-Tab on the same table took 0.300 to 0.285 ms.

The search retains the rows adjacent to the caret. For distant rows it reads up to 4,096 UTF-16 units at a time. It can skip a row after finding an unescaped pipe and content that rules out a delimiter, or two unescaped pipes enclosing a cell without a dash. For a partial row it first discards the initial backslash run and the following unit. A possible delimiter and the header immediately above it still need matching column counts. If a scan makes little progress, the next attempt follows more fully parsed rows. No index survives an edit.

The differential replay compared the entire optional edit against the baseline, including replacement text, replacement range and final selection. All 140,592 command results on 720 documents matched. A separate 6,120-case deep-table corpus also matched and checked both forms of native text storage against Swift strings.

The [focused Release probe](../evidence/2026-12-08-table-navigation-prefix/) measures five representative shapes, including the mismatched-width case. From this PR's checkout, run the following command and inspect the `samples.tsv` in the printed results directory.

```sh
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock bash docs/evidence/2026-12-08-table-navigation-prefix/replay.sh
```
