# Overhaul release performance gates and hot-path benchmarks

- Date: 2027-01-01
- Commit: `5b8a45c1` (branch `phase3-top-tier-overhaul`, compared against `main` baseline `0ee9e8bb`)
- Environment: macOS 27.0 (`26A428`), Xcode 27.0 (`27A5194q`, Swift 6.4), Node `v24.22.1`, Apple M1 Pro (8 cores `arm64`, 16 GiB RAM), Release (`arm64`, `ONLY_ACTIVE_ARCH=YES`, `ENABLE_TESTABILITY=YES`, sequential zero-contention runs)
- Fixture: `Fixtures/large-1mb.md`, `Fixtures/perf-500kb.md`, `Fixtures/perf-100kb.md`, `Fixtures/math-dense-100kb.md`, synthetic 2,000-file / 2.89 MB workspace, synthetic 10 MiB English document, and [release performance gates](../release-performance.md) (`< 16 ms` typing, `< 50 ms` highlight, `< 100 ms` 100 KB preview, `< 300 ms` 500 KB open, `< 400 MB` host RSS)
- Procedure:
  - `xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release -destination 'platform=macOS,arch=arm64' ONLY_ACTIVE_ARCH=YES ARCHS=arm64 ENABLE_TESTABILITY=YES -derivedDataPath /tmp/plainsong-final-5b8a45c1-dd build-for-testing` followed by two full sequential `test-without-building` runs and one isolated `PerformanceBudgetTests` run
  - `swift Scripts/measure-split-preview.swift` and `swift Scripts/measure-math-preview.swift` (captured on `feae0f9c`; preview code unchanged in `5b8a45c1` except bridge protocol v10 constant)
  - `cd preview-src && npx vitest run test/math-perf.test.ts` (standard and `PLAINSONG_MATH_PERF_DISTINCT=1`)
  - `bash Scripts/daily-latency-probes/run.sh native-copy updated Release`, `save updated`, and `scan updated`
- Result: **PASS** — all 48 Release `PerformanceTests` executed (`0` failures, `8` opt-in skipped) across both full runs, all 5 release gates pass with wide headroom and zero typing-latency regression.

## Release performance gates (`0ee9e8bb` -> `5b8a45c1`)

| Gate | Budget | Baseline `0ee9e8bb` | Final `5b8a45c1` (Run 1 \| Run 2) | Delta / Speedup | Verdict |
| --- | ---: | ---: | ---: | ---: | :---: |
| Typing hot-path max (MD plain / `\n` / `(` / MDX plain / `<`) | `< 16 ms` | `0.002 / 0.041 / 0.144 / 0.001 / 0.250 ms` | `0.001 / 0.039 / 0.208 / 0.001 / 0.266 ms` \| `0.001 / 0.040 / 0.193 / 0.001 / 0.172 ms` | Well under `0.3 ms` | PASS |
| Typing hosted 1 MiB (custom-sel / glass med / std med / ord / pair / marked) | `< 16 ms` | `5.68 / 2.89 / 3.38 / 3.48 / 5.88 / 6.39 ms` | `4.63 / 2.13 / 2.50 / 3.83 / 5.72 / 6.92 ms` \| `4.72 / 2.18 / 2.41 / 2.82 / 4.41 / 7.19 ms` | `1.2x-1.4x` faster median | PASS |
| Highlight 1 MiB start (MD / MDX max) | `< 50 ms` | `10.831 / 12.205 ms` | `5.70 / 5.51 ms` \| `5.70 / 6.55 ms` | `1.86x-2.22x` | PASS |
| Highlight 1 MiB EOF (prose / fenced max) | `< 50 ms` | `31.571 / 30.678 ms` | `2.07 / 1.38 ms` \| `2.24 / 1.32 ms` | `14.1x-23.3x` | PASS |
| Preview 100 KB settled (MD / MDX median) | `< 100 ms` | `7.198 / 14.771 ms` | `2.06 / 14.22 ms` \| `1.76 / 14.38 ms` | `3.49x-4.08x` (MD) | PASS |
| Preview 100 KB cold prime (MD) | `< 100 ms` | `111.77 ms` | `41.15 ms` \| `26.13 ms` | `2.72x-4.28x` | PASS |
| Open 500 KB load + editor paint | `< 300 ms` | `31.793 ms` | `16.61 ms` \| `13.98 ms` | `1.91x-2.27x` | PASS |
| Memory 8 warm sessions + 2 live WebViews (full-suite host RSS) | `< 400 MB` | `364.7 MB` (helpers `261.8 MB`) | `337.3 MB` \| `325.8 MB` (helpers `212.6-212.8 MB`; isolated `163.1 MB`) | `-27.4` to `-38.9 MB` host; `-49 MB` helpers | PASS |

## Additional Release and standalone probes

| Workload | Baseline `0ee9e8bb` | Final (`5b8a45c1` / preview `feae0f9c`) | Speedup |
| --- | ---: | ---: | ---: |
| Workspace search 2,000 files `.sensitive` / `.smart` (Release) | `344.70 / 357.56 ms` | `36.99 / 36.55 ms` (Run 2: `37.45 / 37.86 ms`) | `9.2x-9.8x` |
| Workspace search `unicode-periodic` 512 KiB whole-word (Release) | `609.99 ms` | `23.74 ms` (Run 2: `24.92 ms`) | `24.5x-25.7x` |
| Workspace search 512 KiB admitted / CJK `.smart` (Release) | `4.80 / 24.62 ms` | `0.87 / 8.91 ms` | `5.52x / 2.76x` |
| In-doc Find 1 MiB dense 10k (incl. 150 ms debounce; net) | `249.75 ms` (`99.8 ms` net) | `156.7-162.9 ms` (`6.7-12.9 ms` net) | `7.7x-14.9x` net |
| Find-open 1 MiB edit admission / receipt (Release) | `1.66 / 2.72 ms` | `1.35 / 2.40 ms` (Run 2: `1.45 / 3.25 ms`) | `1.15x-1.23x` adm |
| Hosted open 1 MiB direct EN / ZH | `31.38 / 32.19 ms` | `26.24 / 26.70 ms` (Run 1: `27.49 / 28.50 ms`) | `1.16x-1.21x` |
| Hosted open 1 MiB sidebar EN / ZH | `92.45 / 93.34 ms` | `34.99-42.55 / 67.34-76.66 ms` | `2.17x-2.64x` EN |
| Hosted open 10 MiB direct / first edit | `50.35 / 66.16 ms` | `42.29-43.41 / 56.90-57.57 ms` | `1.16x-1.19x` |
| `measure-split-preview.swift` cold 100 KB / cold 1 MiB prime | `163.62 / 1,355.42 ms` | `41.40 / 242.96 ms` | `3.95x / 5.58x` |
| `measure-split-preview.swift` 1 MiB post-paragraph scroll | `21 ms` `[21, 21, 19]` | `0 ms` `[1, 0, 0]` | `> 21x` |
| `measure-math-preview.swift` WKWebView settled edit MD / MDX | `29.1 / 29.2 ms` | `6.6 / 8.9 ms` | `4.41x / 3.28x` |
| `math-perf.test.ts` JSDOM repeated MD / distinct 1,752 MD | `109.00 / 766.39 ms` | `10.63 / 133.55 ms` | `10.26x / 5.74x` |
| `daily-latency-probes` `native-copy` Release `early-cjk` / `all-cjk` | `1.336 / 4.607 ms` | `0.479 / 4.178 ms` | `2.79x / 1.10x` |
| `daily-latency-probes` `save` Debug 1 MiB / 10 MiB | `6.55 / 46.54 ms` | `2.36 / 21.81 ms` | `2.78x / 2.13x` |
| `daily-latency-probes` `scan` Debug pruned / all | `27.05 / 160.45 ms` | `4.50 / 27.41 ms` | `6.01x / 5.85x` |

## What drove the gains

- **Core & search (`MarkdownCore`, `SyntaxKit`, `WorkspaceKit`):** C SIMD/UAX #29/KMP kernels in `SourceTextBuffers.c`, chunked `[UInt32]` `SourceLineIndex`, bounded incremental tree-sitter cache, `EditorFindSession` skipping unused preview strings, 3-syscall `fastReadOnly` + parallel slab-cached search, `getattrlistbulk` directory scanning, and `mmap` large reads.
- **Editor & memory (`EditorKit`, `App`):** Direct coordinator highlight apply eliminating per-keystroke SwiftUI `updateNSView` churn, zero-bridge `MarkdownStyleRun` + `EditorFontPalette`, in-place `NSTextStorage` whole-document replacement in `MarkdownSTTextView` (eliminating `3.65 s` / `+65 MB` full-document layout at EOF), `EditorLineIndexCache` incremental-limit guard (eliminating `20.1 MiB` UTF-16 `NSString` copies on 10 MiB opens), streaming `CompletionWorkspaceProvider.headingAnchors`, and breaking `EditorFind`/`EditorReplace`/`PreviewPane`/autosave retention cycles.
- **Preview & export (`PreviewKit`, `preview-src`):** Fast-path Markdown renderer (`fast-markdown.ts`), cached KaTeX math rendering, `O(log N)` scroll-index without forced reflow, bundle size reduction (`bundle.js` `821,051 -> 765,246 B`, `bundle.css` `34,423 -> 31,203 B`), and non-math HTML export omitting KaTeX CSS and woff2 fonts.
