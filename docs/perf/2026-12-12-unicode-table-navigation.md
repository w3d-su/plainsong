# Shift-Tab above unframed Unicode table rows

- Date: 2026-12-12
- Baseline: `7df339a4` (merged #364). Candidate: `a67263f5`.
- Environment: macOS 26.6.2, Xcode 26.6, Apple M4 Pro (Virtual), Swift Release (`-O -whole-module-optimization`).
- Fixture: [table navigation probe](../evidence/2026-12-08-table-navigation-prefix/Probe.swift), with CRLF rows and no outer pipes for the Unicode cases.
- Result: every proposed edit matched the expected replacement and UTF-16 selection. Large Unicode tables improved; the short tables never enter the block scan.

| Body rows above the final cell pair | Baseline median (ms) | Candidate median (ms) |
| --- | ---: | ---: |
| 8,192 CJK (`茶\|葉`) | 0.4371 | 0.0637 |
| 8,192 emoji (`😀\|😀`) | 4.7857 | 0.0756 |
| 8,192 ASCII | 0.1185 | 0.1182 |
| 4 CJK | 0.0059 | 0.0050 |
| 4 emoji | 0.0051 | 0.0051 |
| 4 ASCII | 0.0065 | 0.0057 |

The timer covers `MarkdownEditing.apply` on native text storage, not physical input or display. The [16 ms keystroke-to-screen gate](../release-performance.md) remains **unmeasured**. Only Tab and Shift-Tab enter this scan; ordinary typing, Enter and formatting do not.

## Reproduction

From the repository root, adapt the [existing replay](../evidence/2026-12-08-table-navigation-prefix/replay.sh) in a temporary directory. Replace its delimiter and escaped-pipe workloads with CJK and emoji. After the initial replay, repeat its eight-process order five times and take the median per workload and revision (100 samples each).

```sh
src=docs/evidence/2026-12-08-table-navigation-prefix
probe=$(mktemp -d)
sed -e 's/^repo=.*/repo=$PWD/' -e 's/^base=.*/base=7df339a4/' "$src/replay.sh" > "$probe/replay.sh"
sed -e 's/"delimiter", header, "|---|---|/"cjk", header, "茶|葉/' \
    -e 's/"escaped", header, #"a\\\\|b"#/"emoji", header, "😀|😀"/' "$src/Probe.swift" > "$probe/Probe.swift"
bash "$probe/replay.sh" HEAD | tee "$probe/run.log"
out=$(awk '/^Results / {print $2}' "$probe/run.log")
for i in 1 2 3 4 5; do
    for arm in base candidate candidate base candidate base base candidate; do
        "$out/$arm/probe" >> "$out/$arm.tsv" || exit 1
    done
done
```

Each TSV contains row count, shape, sample number and elapsed nanoseconds.
