# Preview render with the line-break setting, interleaved against main

- Date: 2026-12-08
- Commit: base `e9eb49d3` (main); candidate is the commit that adds this file (PR #347,
  `phase3-line-break-display`, code at `069e2d14`)
- Environment: Node pipeline A/B in a Linux cloud container (Ubuntu 24.04, 4-core Intel Xeon,
  15 GB, Node 22.23.5, lockfile packages; both checkouts share the lockfile). The WKWebView A/B
  on the Mac is pending, below.
- Fixture: `Fixtures/perf-100kb.md`, 91,486 bytes, SHA-256
  `abf647e3d51a8c7828aa9fcd6ea8078b55e2c3bfe332a797198712ef66df3297`; the 100 ms preview
  budget in the [release performance gates](../release-performance.md)
- Procedure: below. Eight rounds; each round runs base, candidate `standard` and candidate
  `preserve` in separate Node processes, alternating the order (base first in odd rounds,
  `preserve` first in even rounds)
- Result: Node pipeline, pass: `standard` is within noise of main and its HTML is byte-identical;
  `preserve` adds about 2–3 ms (5%) to a 100 KB whole render and nothing measurable to an edit. WKWebView on the Mac: pending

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

## WKWebView on the Mac (pending)

Still to run before merge: the same edits in the shipping bundle, main against the candidate,
and the candidate with `preserve`. From the repository root on macOS:

```sh
git fetch origin main phase3-line-break-display
probe=$(mktemp -d)
git worktree add --detach "$probe/base" e9eb49d3
git worktree add --detach "$probe/cand" origin/phase3-line-break-display
swiftc Scripts/measure-split-preview.swift -o "$probe/standard"
sed 's/"allowRemoteImages": false,/"allowRemoteImages": false, "lineBreaks": "preserve",/' \
  Scripts/measure-split-preview.swift > "$probe/preserve.swift"
swiftc "$probe/preserve.swift" -o "$probe/preserve"
for arm in base cand cand base; do
  sysctl -n vm.loadavg; "$probe/standard" "$probe/$arm/App/Resources/preview/index.html"
done
for run in 1 2; do
  sysctl -n vm.loadavg; "$probe/preserve" "$probe/cand/App/Resources/preview/index.html"
done
```

Record the `perf-100kb.md` and `large-1mb.md` inline and paragraph lines of each run and the
load averages here. The candidate passes when its `standard` medians stay within main's
run-to-run spread and the `perf-100kb.md` edits stay under 100 ms in both settings.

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
