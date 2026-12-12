# Preview render with the line-break setting, interleaved against main

- Date: 2026-12-08
- Commit: base `e9eb49d3` (main); candidate `80fc4f8b`, PR #347's head when measured
  (`phase3-line-break-display`; its code is `069e2d14`'s, plus this file)
- Environment: WKWebView A/B on an Apple M1 Pro, 16 GB, macOS 27.0 (26A428), Xcode 27.0
  (27A5194q), Swift 6.4, with another worktree's `make test` running (1-minute load 27–63).
  Node pipeline A/B in a Linux cloud container (Ubuntu 24.04, 4-core Intel Xeon, 15 GB,
  Node 22.23.5, lockfile packages; both checkouts share the lockfile), load under 1.
- Fixture: `Fixtures/perf-100kb.md`, 91,486 bytes, SHA-256
  `abf647e3d51a8c7828aa9fcd6ea8078b55e2c3bfe332a797198712ef66df3297`; the 100 ms preview
  budget in the [release performance gates](../release-performance.md). `large-1mb.md` for context.
- Procedure: below. Each A/B interleaves main, candidate `standard` and candidate `preserve` in
  separate processes, base first in odd rounds and `preserve` first in even rounds: ten rounds
  of `Scripts/measure-split-preview.swift` against each checkout's shipping bundle, and eight
  rounds of the Node pipeline
- Result: pass. With `standard` (the default) neither A/B shows a difference from main, and the
  HTML is byte-identical. `preserve` adds about 1 ms to a 100 KB edit in WKWebView and 2–3 ms
  to a whole render in Node. Every timed edit is under 100 ms. The Mac was loaded, so a quiet
  rerun would tighten the numbers

## Typing path

Nothing new runs per keystroke. The Swift additions (the render-submission key's `lineBreaks`,
`recordSentSettings`, one field in the render message) run in `PreviewController.render`,
which `observe(_:)` reaches only after the 150 ms debounce, or when the pane appears or the
setting changes. The editor and its typing gates are untouched, so no typing measurement is
claimed. What changed is the preview render that follows an edit, measured here.

## Node pipeline, base against candidate

Milliseconds. Whole renders: 3 warm-ups, then 10 samples per process (80 per arm). Edits: the
live preview's `SegmentedRenderer`, primed and warmed, then 15 one-word edits and 10 paragraph
insertions in the middle paragraph per process, as in `Scripts/measure-split-preview.swift`;
each edit re-rendered one segment in every arm. The 1-minute load was 0.47–0.84.

| Workload | main median | `standard` median | `preserve` median | main / `standard` / `preserve` p90 |
|---|---:|---:|---:|---|
| Whole render, Markdown | 55.10 | 54.27 | 56.79 | 70.99 / 67.68 / 74.45 |
| Whole render, MDX (budget test's wrapper) | 57.41 | 56.42 | 59.66 | 72.66 / 66.36 / 71.04 |
| One-word edit, segmented | 3.84 | 3.81 | 3.90 | 5.59 / 4.88 / 4.83 |
| Paragraph insertion, segmented | 2.49 | 2.61 | 2.73 | 4.02 / 4.36 / 4.32 |

Per-round medians, rounds 1–8:

| Workload | Arm | Samples |
|---|---|---|
| Whole Markdown | main | 54.51, 55.74, 53.99, 51.77, 58.26, 55.73, 57.91, 57.64 |
| | `standard` | 58.90, 52.76, 63.44, 50.62, 50.90, 55.77, 54.08, 56.54 |
| | `preserve` | 58.24, 52.85, 58.61, 57.18, 57.00, 57.45, 55.62, 53.89 |
| Whole MDX | main | 57.11, 56.25, 56.59, 53.82, 57.25, 58.33, 60.63, 61.20 |
| | `standard` | 59.82, 54.65, 59.05, 52.34, 52.01, 57.03, 56.88, 60.90 |
| | `preserve` | 60.09, 56.14, 63.36, 61.93, 59.42, 62.72, 55.35, 55.97 |
| One-word edit | main | 3.73, 3.45, 3.83, 3.77, 5.64, 3.91, 3.74, 4.27 |
| | `standard` | 3.64, 3.89, 4.03, 3.54, 3.89, 3.86, 3.50, 4.26 |
| | `preserve` | 3.86, 3.64, 4.03, 3.96, 3.90, 3.90, 3.63, 3.78 |
| Paragraph insertion | main | 2.47, 2.34, 2.43, 2.57, 2.47, 2.93, 2.48, 2.82 |
| | `standard` | 2.37, 2.54, 2.98, 2.32, 2.86, 2.51, 2.34, 2.69 |
| | `preserve` | 2.57, 3.12, 2.87, 2.73, 2.67, 2.78, 2.44, 3.04 |

The `standard` whole-render HTML equals main's byte for byte (Markdown 105,985 bytes, MDX
106,571), with no `<br>`. `preserve` adds 863 and 867 `<br>` elements. An earlier run in the
same container, same procedure, gave the same ordering (whole Markdown medians 52.32 / 50.87 /
54.26 ms). The Linux container is not the shipping WKWebView and its absolute numbers are not
the release gate.

The PR description also reports a whole render on the author's Mac, interleaved, 15 samples
each, Node/jsdom at load ~30: median 82.1 ms `standard` against 82.0 ms `preserve`. That run
compared the two settings, not main against the candidate, and kept only medians.

## WKWebView on the Mac, base against candidate

The probe times a `render` message through the matching `renderComplete` in a fresh offscreen
WKWebView per fixture: the first render, a warm-up edit, three one-word edits and three
paragraph insertions in the middle of the document. Bundles: main
`c99c90c4a1270b77332cf0ba2d4ce9933104493a6f2a9e966fa0a02652634eaf`, candidate
`c3b9f00bd3496b9a4b078d37674b11f8beb887a275af69100928b27698264de6` (SHA-256 of `bundle.js`).
All 30 runs exited 0 and found their markers.

Medians in ms, ten runs per arm; maximum in the last column.

| Workload | main | `standard` | `preserve` | Max, main / `standard` / `preserve` |
|---|---:|---:|---:|---|
| 100 KB, one-word edits (30 each) | 7.14 | 7.59 | 8.44 | 14.18 / 14.60 / 46.28 |
| 100 KB, paragraph insertions (30) | 8.81 | 8.77 | 10.08 | 18.93 / 21.69 / 23.58 |
| 100 KB, all seven edits (70) | 8.04 | 8.57 | 9.71 | 25.40 / 23.44 / 46.28 |
| 100 KB, first render of a fresh view (10) | 131.29 | 135.00 | 147.10 | 189.64 / 170.49 / 190.65 |
| 1 MiB, one-word edits (30) | 13.80 | 14.10 | 13.80 | 17.46 / 26.31 / 15.83 |
| 1 MiB, paragraph insertions (30) | 29.23 | 29.71 | 28.85 | 39.81 / 35.42 / 36.47 |

Per-run medians of the seven 100 KB edits, rounds 1–10:

- main: 9.71, 7.84, 7.37, 7.60, 14.58, 7.80, 7.19, 7.82, 8.49, 7.34
- `standard`: 14.60, 7.61, 13.48, 8.94, 7.39, 7.38, 7.53, 7.51, 8.56, 8.57
- `preserve`: 10.72, 8.63, 9.02, 9.26, 9.46, 9.69, 14.37, 11.25, 8.83, 9.87

Paired by round, `standard` minus main has a median of +0.21 ms and is lower in 4 of 10 rounds;
the rounds that differ most (+6.11, −7.19 ms) go both ways. `preserve` minus `standard` has a
median of +1.16 ms, and its first render is about 12 ms slower. That fits the larger DOM it
builds (863 more `<br>`): this fixture has display math, so its edits take the full DOM patch.
The first render of a fresh view is over 100 ms on main as well (133 ms in
[2026-12-01](2026-12-01-split-preview-paragraph-edits.md)); the preview gate times updates after
the view settles.

An earlier, shorter run (main, `standard`, `standard`, main, then `preserve` twice; load 38–49)
gave 100 KB edit medians of 12.96 and 7.64 ms for main, 18.03 and 11.51 ms for `standard`, and
21.88 and 9.24 ms for `preserve`. Two runs of the same build differed by 2.4×, so the ten-round
set above replaces it.

<details><summary>Raw 100 KB samples, ms (round, arm, 1-minute load; <code>cand</code> is the candidate with <code>standard</code>)</summary>

```text
1 base load=27.02 prime0=189.64 warm1=10.08 inline2=9.06 inline3=11.46 inline4=6.87 paragraph5=9.71 paragraph6=9.04 paragraph7=10.60
1 cand load=32.31 prime0=138.09 warm1=23.44 inline2=11.38 inline3=12.65 inline4=14.60 paragraph5=21.69 paragraph6=9.75 paragraph7=18.62
1 preserve load=33.64 prime0=143.58 warm1=11.70 inline2=10.55 inline3=15.24 inline4=9.61 paragraph5=12.41 paragraph6=10.72 paragraph7=10.03
2 preserve load=32.15 prime0=160.80 warm1=11.09 inline2=8.63 inline3=7.50 inline4=7.78 paragraph5=10.06 paragraph6=8.54 paragraph7=9.29
2 cand load=32.15 prime0=137.95 warm1=14.89 inline2=7.95 inline3=6.74 inline4=6.31 paragraph5=8.98 paragraph6=7.61 paragraph7=6.90
2 base load=30.94 prime0=126.20 warm1=13.27 inline2=7.84 inline3=7.51 inline4=6.11 paragraph5=9.40 paragraph6=7.71 paragraph7=9.63
3 base load=31.02 prime0=135.93 warm1=12.90 inline2=8.23 inline3=6.69 inline4=6.35 paragraph5=8.99 paragraph6=7.37 paragraph7=6.37
3 cand load=31.02 prime0=132.04 warm1=13.48 inline2=11.31 inline3=8.24 inline4=8.46 paragraph5=19.21 paragraph6=14.66 paragraph7=14.82
3 preserve load=31.66 prime0=138.54 warm1=11.20 inline2=9.02 inline3=7.18 inline4=8.02 paragraph5=10.19 paragraph6=8.97 paragraph7=9.70
4 preserve load=31.45 prime0=190.65 warm1=10.64 inline2=8.46 inline3=7.76 inline4=8.41 paragraph5=9.72 paragraph6=10.39 paragraph7=9.26
4 cand load=31.45 prime0=141.57 warm1=13.40 inline2=8.94 inline3=12.66 inline4=8.25 paragraph5=11.12 paragraph6=8.74 paragraph7=8.31
4 base load=33.01 prime0=133.78 warm1=13.08 inline2=8.17 inline3=6.63 inline4=6.57 paragraph5=8.76 paragraph6=7.60 paragraph7=7.38
5 base load=32.77 prime0=126.96 warm1=25.40 inline2=13.02 inline3=8.99 inline4=14.18 paragraph5=16.71 paragraph6=18.93 paragraph7=14.58
5 cand load=32.77 prime0=108.71 warm1=11.56 inline2=7.39 inline3=6.15 inline4=6.03 paragraph5=9.34 paragraph6=9.41 paragraph7=6.95
5 preserve load=33.27 prime0=137.48 warm1=10.54 inline2=9.39 inline3=8.03 inline4=9.60 paragraph5=9.99 paragraph6=9.21 paragraph7=9.46
6 preserve load=33.27 prime0=147.37 warm1=10.42 inline2=9.30 inline3=7.76 inline4=7.57 paragraph5=10.30 paragraph6=9.69 paragraph7=10.10
6 cand load=36.29 prime0=170.49 warm1=12.31 inline2=7.10 inline3=6.67 inline4=6.08 paragraph5=8.79 paragraph6=7.38 paragraph7=7.65
6 base load=37.31 prime0=129.67 warm1=11.12 inline2=7.80 inline3=7.09 inline4=6.03 paragraph5=9.34 paragraph6=7.23 paragraph7=7.97
7 base load=37.31 prime0=130.65 warm1=11.72 inline2=7.19 inline3=6.80 inline4=6.77 paragraph5=8.87 paragraph6=7.40 paragraph7=7.18
7 cand load=36.96 prime0=130.14 warm1=11.79 inline2=7.53 inline3=6.60 inline4=6.34 paragraph5=9.49 paragraph6=7.95 paragraph7=7.23
7 preserve load=37.53 prime0=149.14 warm1=14.55 inline2=14.37 inline3=9.50 inline4=8.27 paragraph5=23.58 paragraph6=20.86 paragraph7=13.27
8 preserve load=37.53 prime0=184.16 warm1=13.57 inline2=46.28 inline3=11.72 inline4=8.68 paragraph5=10.65 paragraph6=10.74 paragraph7=11.25
8 cand load=37.88 prime0=129.13 warm1=12.05 inline2=7.25 inline3=6.10 inline4=5.96 paragraph5=8.71 paragraph6=7.69 paragraph7=7.51
8 base load=50.54 prime0=126.90 warm1=11.41 inline2=7.10 inline3=5.88 inline4=6.11 paragraph5=9.07 paragraph6=7.82 paragraph7=8.05
9 base load=50.54 prime0=134.06 warm1=19.14 inline2=8.49 inline3=7.67 inline4=8.01 paragraph5=9.86 paragraph6=8.04 paragraph7=10.46
9 cand load=59.39 prime0=130.17 warm1=21.02 inline2=8.56 inline3=8.42 inline4=6.02 paragraph5=10.58 paragraph6=7.52 paragraph7=10.26
9 preserve load=63.20 prime0=125.52 warm1=10.20 inline2=8.25 inline3=7.13 inline4=6.98 paragraph5=9.39 paragraph6=8.83 paragraph7=10.71
10 preserve load=61.34 prime0=146.83 warm1=11.83 inline2=8.78 inline3=7.79 inline4=7.40 paragraph5=9.87 paragraph6=14.11 paragraph7=10.12
10 cand load=61.34 prime0=151.91 warm1=11.40 inline2=7.89 inline3=8.57 inline4=7.65 paragraph5=8.64 paragraph6=9.92 paragraph7=7.68
10 base load=58.51 prime0=131.93 warm1=14.28 inline2=7.34 inline3=6.93 inline4=6.44 paragraph5=10.40 paragraph6=7.01 paragraph7=7.42
```

</details>

Commands, from the repository root on macOS:

```sh
git fetch origin main phase3-line-break-display
probe=$(mktemp -d)
git worktree add --detach "$probe/base" e9eb49d3
git worktree add --detach "$probe/cand" 80fc4f8b
swiftc "$probe/cand/Scripts/measure-split-preview.swift" -o "$probe/standard"
sed 's/"allowRemoteImages": false,/"allowRemoteImages": false, "lineBreaks": "preserve",/' \
  "$probe/cand/Scripts/measure-split-preview.swift" > "$probe/preserve.swift"
swiftc "$probe/preserve.swift" -o "$probe/preserve"
cd "$probe/cand"
run() { # label, binary, bundle checkout
  load=$(sysctl -n vm.loadavg | awk '{print $2}')
  out=$("$probe/$2" "$probe/$3/App/Resources/preview/index.html" 2>&1); code=$?
  for f in perf-100kb.md large-1mb.md; do
    printf '%s %s load=%s exit=%s %s:' "$round" "$1" "$load" "$code" "$f"
    printf '%s\n' "$out" | awk -v f="$f" '$1==f && $2!="scroll" {printf " %s%s=%s", $2, $3, $4}'
    echo
  done
}
for round in 1 2 3 4 5 6 7 8 9 10; do
  if [ $((round % 2)) -eq 1 ]; then run base standard base; run cand standard cand; run preserve preserve cand
  else run preserve preserve cand; run cand standard cand; run base standard base; fi
done
```

## Reproduction (Node)

In each checkout's `preview-src`, after `npm ci`:

```sh
printf '%s\n' 'export { renderWholeDocument } from "./src/pipeline";' \
  'export { SegmentedRenderer } from "./src/segmented-render";' \
  'export { PreviewMathSlots } from "./src/math-fragments";' > bench-entry.ts
npx esbuild bench-entry.ts --bundle --minify --format=esm --platform=node \
  --alias:acorn=./node_modules/acorn/dist/acorn.mjs --outfile=/tmp/bench/<base|cand>.mjs
```

`run.mjs <bundle> <fixture> <standard|preserve>` prints one JSON line of samples. Main's
functions ignore the extra `lineBreaks` argument.

```js
import { readFileSync } from "node:fs";
import { performance } from "node:perf_hooks";
const [bundle, fixture, lineBreaks] = process.argv.slice(2);
const { renderWholeDocument, SegmentedRenderer, PreviewMathSlots } = await import(bundle);
const md = readFileSync(fixture, "utf8");
const mdx = `import PerformanceCard from "./PerformanceCard"\n\n<PerformanceCard tone="info" />\n\n${md}`;
const time = async (f) => { const t = performance.now(); await f(); return performance.now() - t; };
const out = { wholeMd: [], wholeMdx: [], inline: [], paragraph: [] };
for (let i = 0; i < 3; i++) {
  await renderWholeDocument("md", md, new PreviewMathSlots(), lineBreaks);
  await renderWholeDocument("mdx", mdx, new PreviewMathSlots(), lineBreaks);
}
for (let i = 0; i < 10; i++) {
  out.wholeMd.push(await time(() => renderWholeDocument("md", md + `\n\nWhole${i}\n`, new PreviewMathSlots(), lineBreaks)));
  out.wholeMdx.push(await time(() => renderWholeDocument("mdx", mdx + `\n\nWhole${i}\n`, new PreviewMathSlots(), lineBreaks)));
}
const p = md.indexOf("This deterministic paragraph", Math.floor(md.length / 2));
const b = md.indexOf("\n\n", p);
const left = md.slice(0, b), right = md.slice(b);
const r = new SegmentedRenderer("md", undefined, lineBreaks);
await r.renderPreview(md, new PreviewMathSlots());
let src = left + " AuditSample0" + right;
await r.renderPreview(src, new PreviewMathSlots());
for (let v = 1; v <= 15; v++) {
  src = src.replace(`AuditSample${v - 1}`, `AuditSample${v}`);
  out.inline.push(await time(() => r.renderPreview(src, new PreviewMathSlots())));
}
for (let v = 1; v <= 10; v++) {
  src = left + " AuditSample15" + Array.from({ length: v }, (_, k) => `\n\nAuditPara${k}`).join("") + right;
  out.paragraph.push(await time(() => r.renderPreview(src, new PreviewMathSlots())));
}
console.log(JSON.stringify(out));
```

The rounds ran `node run.mjs /tmp/bench/base.mjs Fixtures/perf-100kb.md standard`, then the
candidate bundle with `standard` and `preserve`, reversing the three in even rounds.
