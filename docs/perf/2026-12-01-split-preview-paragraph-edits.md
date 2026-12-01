# Long Markdown edits in split preview

Measured December 1, 2026, on an Apple M1 Pro, macOS 27.0 (26A428), Xcode 27.0. Both minified bundles came from the same working tree based on `d9851d6c`, including its math-fragment changes. SHA-256 of `App/Resources/preview/bundle.js` was `df2e943a5812c87f44651f8ac935c12f0ec7dc370ef5985600a6964560c339da` before the localized DOM patch and `1da9dccd2a24cd2e6a063f50e428fa72085d237023cd55783ab219bc5f829f07` after it.

## Results

The patch was published in PR #321 at `96e12524` against `c5864786`. The two bundle hashes above identify the actual measured artifacts, including the intermediate build before the cold-render change.

Median milliseconds from sending the full source through the native bridge to receiving its matching `renderComplete`. Each edit column pools six measurements, three per run. First render has two observations per bundle.

| Fixture | First render, before → after | Inline edit, before → after | Insert paragraph, before → after |
| --- | ---: | ---: | ---: |
| `large-1mb.md`, 1,048,962 bytes | 1,417 → 1,346 | **168.3 → 15.6** | **313.5 → 29.1** |
| `perf-100kb.md`, 91,486 bytes, includes display math | 167 → 133 | 6.4 → 6.9 | 8.0 → 9.3 |
| `meeting-notes.md`, 988 bytes | 33 → 31 | 4.2 → 5.9 | 3.9 → 3.6 |

Raw long-document timings in execution order, in milliseconds.

| Run | First render | Inline edits | Paragraph insertions | First scroll callback after each insertion |
| --- | ---: | --- | --- | --- |
| Before 1 | 1577.75 | 280.82, 218.13, 168.71 | 355.74, 419.63, 319.04 | 26, 21, 20 |
| After 1 | 1307.69 | 17.69, 14.38, 21.91 | 30.44, 27.77, 31.28 | 20, 22, 19 |
| After 2 | 1384.40 | 16.24, 15.02, 14.33 | 31.19, 26.24, 27.06 | 20, 20, 18 |
| Before 2 | 1256.98 | 167.94, 145.41, 143.82 | 277.67, 290.87, 308.00 | 22, 325, 22 |

The local patch reduced the two warm long-document edit medians by about 91%. Paragraph insertion still writes source anchors after the edit. The first subsequent scroll callback had a median of 22 ms before and 20 ms after. Small single-segment documents and documents with math use the full DOM patch. The first-render timings are descriptive given the two samples per version.

## Reproduction

From the repository root on macOS, use `make preview-bundle`, then `swift Scripts/measure-split-preview.swift`. An optional argument selects the `index.html` of a saved preview bundle. Run the baseline, updated, updated and baseline bundles in that order. Each run opens a fresh 900 × 750 offscreen WKWebView for each fixture, primes it and warms it with a prose edit. Three replacements then change the same word near the middle of the long fixture. The following three edits each add one paragraph there.

After each timed render the probe checks the marker, waits for fonts, forces layout, then measures two scroll callbacks separately. The native editor's 150 ms debounce, physical display presentation and iOS device timings are outside the measured interval. These are measurements of an ordinary typing scenario in split preview. The project has no separate hard budget for this 1 MiB paragraph-insertion measurement.
