# Preview heading IDs in a document that repeats a heading

- Date: 2026-12-22
- Commit: the change that adds this file, against `main` at `2d7fdfb0`
- Environment: Apple M1 Pro, macOS 27.0 (26A428), Node 24.22.1. The one-minute load average was 6.6.
- Fixture: generated heading lists, shown in the probe below
- Procedure: bundle `preview-src/src/heading-anchors.ts` from each revision, then run the probe on both:

  ```bash
  (cd preview-src && npm ci && node_modules/.bin/esbuild src/heading-anchors.ts --bundle --format=esm --platform=node --outfile=/absolute/path/new.mjs)
  node ids.mjs /absolute/path/old.mjs /absolute/path/new.mjs
  ```
- Result: median of nine runs per version. Both versions gave the same IDs for all
  200,000 random documents. No release budget covers this step on its own.

| Headings in one document | Before (ms) | After (ms) |
| --- | ---: | ---: |
| 4,096 different | 0.221 | 0.239 |
| 4,096 identical | 511.586 | 0.534 |
| 200 identical | 1.066 | 0.023 |

Before, each repeated heading tried `-1`, `-2` and so on from the start, so the cost grew
with the square of the repeats. Now each base remembers its next suffix. This measures
only ID allocation in Node, not parsing, WebKit layout or typing latency.

```js
import assert from "node:assert/strict";
const [{ HeadingSlugAllocator: Old }, { HeadingSlugAllocator: New }] = await Promise.all(
  process.argv.slice(2, 4).map((path) => import(path)));
const ids = (Allocator, bases) => { const slugs = new Allocator(); return bases.map((base) => slugs.next(base)); };

// Same IDs: 200,000 random documents built to collide with generated suffixes.
const parts = ["a", "a-1", "a-1-1", "a-2", "a-3", "a-2-1", "b", "b-1", "section", "section-1", "", "-1", "標題", "標題-1"];
let seed = 1;
const random = (limit) => (seed = (seed * 48271) % 2147483647) % limit;
for (let round = 0; round < 200_000; round++) {
  const bases = Array.from({ length: 1 + random(12) }, () => parts[random(parts.length)]);
  assert.deepEqual(ids(New, bases), ids(Old, bases));
}

// Time to allocate every ID of one document, median of 9 alternating runs.
for (const [name, bases] of [
  ["4,096 different headings", Array.from({ length: 4096 }, (_, index) => `title-${index}`)],
  ["4,096 identical headings", Array(4096).fill("title")],
  ["200 identical headings", Array(200).fill("title")],
]) {
  const times = [[], []];
  for (let run = 0; run < 18; run++) {
    const start = performance.now();
    ids(run % 2 ? New : Old, bases);
    times[run % 2].push(performance.now() - start);
  }
  console.log(name, times.map((values) => values.sort((a, b) => a - b)[4].toFixed(3)).join(" -> "), "ms");
}
```
