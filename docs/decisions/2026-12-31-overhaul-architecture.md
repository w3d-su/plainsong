# Architectural overhaul: hot-path redesign, 50.0% LOC consolidation, and unlimited-time technical re-evaluation

## Executive Decision Summary

On branch `phase3-top-tier-overhaul` (base `0ee9e8bb` → `5b8a45c1`, with release
benchmark evidence recorded in
[`docs/perf/2027-01-01-overhaul-release-gates.md`](../perf/2027-01-01-overhaul-release-gates.md)),
Plainsong adopted a repository-wide architectural overhaul combining algorithmic hot-path
redesign, structural consolidation across all 11 first-party production subsystems, and
targeted security, memory-retention, and correctness hardening, while preserving strict
layering (`project-reference.md` §17.3), the zero-new-dependency policy (§2, §17.7),
Swift 6 strict concurrency without `DispatchQueue.global` (§17.9), and the 400-line file
ceiling (§17.10).

### Verified Codebase Footprint (`0ee9e8bb` → `5b8a45c1`)

First-party production source across `.swift`, `.c`, `.h`, `.ts`, `.css`, and `.html`
(excluding vendored C grammars under `Packages/SyntaxKit/Sources/TreeSitter*` and
generated bundles under `App/Resources/preview/`):

| Subsystem | Baseline (`0ee9e8bb`) | Overhaul (`5b8a45c1`) | Net LOC Change |
| --- | ---: | ---: | ---: |
| `Packages/MarkdownCore/Sources` | 68 files / 12,230 LOC | 36 files / 7,600 LOC | −4,630 (−37.9%) |
| `Packages/SyntaxKit/Sources/SyntaxKit` | 11 files / 2,338 LOC | 6 files / 1,202 LOC | −1,136 (−48.6%) |
| `Packages/WorkspaceCore/Sources` | 8 files / 991 LOC | 7 files / 914 LOC | −77 (−7.8%) |
| `Packages/EditorKit/Sources` | 105 files / 14,435 LOC | 26 files / 7,062 LOC | −7,373 (−51.1%) |
| `Packages/EditorKitIOS/Sources` | 23 files / 2,133 LOC | 7 files / 1,202 LOC | −931 (−43.6%) |
| `Packages/PreviewKit/Sources` | 46 files / 6,417 LOC | 15 files / 3,127 LOC | −3,290 (−51.3%) |
| `preview-src/src` | 34 files / 5,411 LOC | 18 files / 2,581 LOC | −2,830 (−52.3%) |
| `Packages/WorkspaceKit/Sources` | 60 files / 15,010 LOC | 36 files / 9,549 LOC | −5,461 (−36.4%) |
| `Packages/WorkspaceKitIOS/Sources` | 46 files / 6,838 LOC | 14 files / 3,761 LOC | −3,077 (−45.0%) |
| `App` | 209 files / 40,979 LOC | 59 files / 16,302 LOC | −24,677 (−60.2%) |
| `AppIOS` | 75 files / 12,087 LOC | 20 files / 6,127 LOC | −5,960 (−49.3%) |
| **Total first-party source** | **685 files / 118,869 LOC** | **244 files / 59,427 LOC** | **−59,442 (−50.01%)** |

*(Including the unchanged 4-line `Packages/MarkdownCore/Sources/SourceTextBuffers/include/module.modulemap` gives 686 → 245 files and 118,873 → 59,431 LOC, −50.00% reduction.)*

Key structural invariants upheld on `5b8a45c1`:

- **File-size ceiling (§17.10):** **0** first-party production files exceed 400 lines (down
  from **43** files > 400 lines at `0ee9e8bb`, where the largest was 1,471 lines).
- **Preview bundle budget (§7.4):** `App/Resources/preview/bundle.js` shrank from
  **821,051 → 765,246 bytes** (−6.8%, well below the 1 MB ceiling; bridge protocol v10),
  and `bundle.css` shrank from **34,423 → 31,203 bytes** (−9.4%); lazily loaded
  `mermaid.js` remains unchanged at 3,457,964 bytes.
- **Frozen iOS C0 contracts (`docs/ios/contracts.md`):** **0-byte diff** vs `0ee9e8bb` on
  all 8 frozen seam files across `WorkspaceKitIOS` (`Contracts.swift`,
  `DocumentContracts.swift`, `ImageContracts.swift`), `PreviewKit`
  (`PreviewAssetReading.swift`, `PreviewContracts.swift`, `PreviewContractExports.swift`),
  and `AppIOS` (`State/Contracts.swift`, `State/FeatureContracts.swift`). The four shared
  core contract files (`MarkdownCore/IOSDocumentContracts.swift`,
  `WorkspaceCore/Contracts.swift`, `EditorKitIOS/Contracts.swift`, and consolidated
  `SyntaxKit/SyntaxContracts.swift`) preserved 100% public API compatibility with **0-byte
  diffs** across all 7 contract consumer test suites.
- **Correctness & security defects closed:** 181 audited edge-case, concurrency, security,
  and lifecycle defects fixed across Waves 1–3 (spanning Core/Syntax/WorkspaceCore,
  PreviewKit/`preview-src`, EditorKit/EditorKitIOS, WorkspaceKit, WorkspaceKitIOS
  `IOS1`–`IOS18`, macOS `App` 28 fixes, iOS `AppIOS` `APP1`–`APP29`, and Wave 3
  integration/script fixes), backed by regression tests without weakening any existing gate.
- **Dependencies & boundaries:** 0 Swift or npm packages added; 0 `DispatchQueue.global`
  calls; `Scripts/check-source-boundaries.sh`, `Scripts/check-preview-webview-layering.py`,
  and `Scripts/check-sparkle-layering.sh` remain green.

---

## Executed Architectural Redesigns by Layer

### 1. Core & Parsing (`MarkdownCore`, `SyntaxKit`, `WorkspaceCore`)

- **C SIMD, UAX #29, and KMP text kernels (`Packages/MarkdownCore/Sources/SourceTextBuffers/SourceTextBuffers.c`, `include/SourceTextBuffers.h`):**
  Moved hot character-buffer operations into low-overhead C kernels invoked by
  `ExactSourceText.swift`, `TextStatistics.swift`, `TextSearchLiteralCursor.swift`, and
  `SourceLineIndex.swift`:
  - `plainsong_copy_ascii` and `plainsong_utf16_to_utf8` for SIMD ASCII fast-path copying
    and single-pass UTF-16 → UTF-8 encoding with unpaired-surrogate detection.
  - `plainsong_is_ascii`, `plainsong_line_starts`, and `plainsong_utf8_line_starts` for
    `memchr`-accelerated newline indexing.
  - `plainsong_ascii_stats` for single-pass CRLF-aware character, UAX #29 word, and line
    counting on ASCII buffers.
  - `plainsong_next_ascii_match`, `plainsong_next_utf16_kmp`, and `plainsong_classify_utf16`
    for linear-time KMP literal search with Unicode hazard bitmask classification.
- **Chunked `SourceLineIndex` (`Packages/MarkdownCore/Sources/MarkdownCore/SourceLineIndex.swift`):**
  Replaced a flat array of absolute UTF-16 line offsets (where an edit near the top shifted
  every subsequent line start in O(L)) with chunked `Block` buckets (~256 lines per block)
  storing relative offsets against a per-block `baseOffset`. Single-line edits now shift
  only the affected block and subsequent block base offsets in O(√L), and both macOS
  (`EditorScrollLineIndex`) and iOS (`IOSSourceLineIndex`) share this implementation.
- **Single-pass AST visitor & incremental `MutableTree.edit` cache (`Packages/SyntaxKit/Sources/SyntaxKit/MarkdownSyntaxParser.swift`, `MarkdownSyntaxParser+Visitor.swift`):**
  Unified syntax token collection, WYSIWYG fold extraction, and table-region extraction into
  a single AST pass (`analyze(fragment:request:)`), removed dead YAML schema boilerplate,
  and added `parseBlockTree(_:)` caching: identical sources reuse `cachedBlockTree` in O(1),
  and local edits on fragments ≥ 2,048 UTF-16 units compute an `InputEdit` and call
  `oldTree.edit(edit)` before incremental reparsing. Public syntax declarations were
  consolidated into `SyntaxContracts.swift`.
- **Yams AST frontmatter spans & canonical export titles (`Packages/MarkdownCore/Sources/MarkdownCore/Frontmatter.swift`, `FrontmatterWriteback.swift`):**
  `ParsedMapping` composes the YAML AST via `Yams.compose(yaml:)` and extracts exact line
  spans (`topLevelEntries`, `valueSpanEndIndex`) using LibYAML marks so continuation lines
  inside quoted scalars cannot impersonate top-level keys, quoted booleans/dates preserve
  types, comments survive localized edits, and every writeback is verified via
  `writebackReadsBack`. `Frontmatter.exportTitle(from:)` became the single canonical title
  reader shared with `ExportFileName`.
- **Single-pass RFC 8259 theme JSON parser (`Packages/MarkdownCore/Sources/MarkdownCore/CustomThemeDocument.swift`):**
  Replaced multi-pass JSON/Foundation validation with `StrictJSONParser`, a single-pass
  strict RFC 8259 recursive-descent parser enforcing depth ≤ 32, unique object keys, exact
  integer syntax, and closed schema keys inside `CustomThemeValidation`.
- **SVG foreign-namespace and CSS/SMIL hardening (`Packages/MarkdownCore/Sources/MarkdownCore/SVGImageValidator.swift`):**
  Enforced an explicit namespace allowlist (`allowedNamespaces`), blocked foreign/active
  elements (`forbiddenElements`), rejected non-XML processing instructions and DOCTYPEs
  (`prologIssue`), and scanned CSS-valued and SMIL animation attributes (`cssValuedAttrs`,
  `smilValueAttrs`, `attributeRejection`) after decoding CSS escapes and stripping comments.
- **Portable workspace tree & path hardening (`Packages/WorkspaceCore/Sources/WorkspaceCore/`):**
  Consolidated path normalization, cycle protection, and O(1) snapshot reconciliation across
  `WorkspacePureTree.swift`, `WorkspacePath.swift`, `WorkspacePathByteKey.swift`,
  `WorkspaceDisplayNodeID.swift`, and `WorkspaceSnapshotReconcile.swift`.

### 2. Editor (`EditorKit`, `EditorKitIOS`)

- **Direct coordinator highlight pipeline (`Packages/EditorKit/Sources/EditorKit/MarkdownTextViewCoordinator.swift`, `MarkdownEditorView.swift`):**
  Moved highlight scheduling and application onto `MarkdownTextViewCoordinator`
  (`configureDirectHighlighting`, `scheduleDirectHighlight`, `applyDirectHighlight`) using
  an equatable `EditorHighlightConfiguration` snapshot, `EditorHighlightScheduler`, and
  `EditorHighlightViewport`. Keystrokes and viewport scrolls apply attributes directly to
  `NSTextStorage` without mutating SwiftUI `@State`, eliminating per-keystroke SwiftUI body
  invalidation storms.
- **Zero-bridge `Sendable` style runs & `EditorFontPalette` (`Packages/EditorKit/Sources/EditorKit/MarkdownSyntaxHighlighter.swift`, `MarkdownEditorView.swift`):**
  Replaced off-main `NSAttributedString` / `AttributedString` construction with compact
  `Sendable` value runs (`MarkdownStyleRun` + `MarkdownHighlightStyle`) paired with an
  `OSAllocatedUnfairLock`-cached `EditorFontPalette` that pre-derives regular, bold, italic,
  bold-italic, and heading `NSFont` variants per `(fontName, pointSize)`, eliminating
  per-token CoreText descriptor lookups and cross-actor bridging overhead.
- **High-water TextKit 2 cache trimming & `mutableString` line index (`Packages/EditorKit/Sources/EditorKit/EditorScrollSupport.swift`):**
  `EditorLineIndexCache` now observes `NSTextStorage.didProcessEditingNotification` and
  reads `storage.mutableString` directly (O(edit), zero full-buffer String bridging).
  `EditorTextElementCacheTrimmer` tracks `highestPotentiallyCachedOffset` so sustained
  typing near the top of a large document schedules zero redundant idle trim tasks once the
  tail below the viewport has been trimmed.
- **O(log N) viewport culling & O(1) 2-range `⌘G` Find stepping (`Packages/EditorKit/Sources/EditorKit/EditorFindMatchHighlight.swift`):**
  `EditorFindMatchHighlight.apply` binary-searches sorted match ranges to decorate only the
  padded viewport window and uses `updateCurrentMatchOnly` to restyle only the previous and
  new current match ranges when `⌘G` / `⇧⌘G` advances `currentIndex` without changing the
  match set or materialisation window.
- **Zhuyin IME single-copy local slice & commit clamp (`Packages/EditorKit/Sources/EditorKit/MarkdownSTTextView.swift`):**
  Replaced full-document copies during marked-text key handling with
  `MarkedTextLocalSnapshot`, which reads only the marked range plus 32 UTF-16 units on each
  side directly from `storage.mutableString`, and hardened `commitMarkedInsert` to clamp
  replacement ranges and validate inserted text in place without full-buffer bridging.
- **iOS editor direct storage, CoreText gutter & run diffing (`Packages/EditorKitIOS/Sources/EditorKitIOS/`):**
  `IOSSourceEditorController.textStorageDidProcessEditing` updates `IOSSourceLineIndex`
  directly from `textView.textStorage.mutableString`; `IOSLineNumberGutterView`
  (`Presentation/IOSLineNumberGutter.swift`) renders line numbers from a bounded 1,024-entry
  `CTLine` cache via `CTLineDraw`; and `IOSHighlightPresenter`
  (`Presentation/IOSHighlightPresenter.swift`) diffs style runs via
  `NSTextStorage.restyle(_:style:clearOwned:editing:)` so unchanged runs do not trigger
  redundant TextKit 2 re-layout.

### 3. Preview & Export (`PreviewKit`, `preview-src`)

- **Fast-path Markdown segment renderer (`preview-src/src/fast-markdown.ts`):**
  Added `tryFastMarkdownSegment` as a single-pass renderer for ordinary Markdown prose,
  headings, lists, code fences, tables, and math inside `SegmentedRenderer`
  (`preview-src/src/segmented-render.ts`) and `preview-src/src/pipeline.ts`, falling back
  transparently to the full unified/remark/rehype pipeline whenever complex Markdown, raw
  HTML, autolinks, or MDX constructs appear.
- **CSS Syntax Level 3 tokenizer sanitizer (`preview-src/src/css-sanitize.ts`):**
  Replaced regex-based CSS filtering with a proper CSS L3 tokenizer (`rewriteCSSURLs`,
  `sanitizeCSSURLs`, `sanitizeStyleText`) that consumes comments, strings, escape sequences,
  and `url()`/`image-set()` arguments in one pass while dropping `@import`, `@namespace`,
  and optional `@font-face` rules—closing token-splicing bypasses such as
  `@im@font-face{}port`.
- **Fail-closed `asset://` URL encoding & descriptor-walked containment (`preview-src/src/images.ts`, `Packages/PreviewKit/Sources/PreviewKit/AssetSecurity.swift`):**
  `assetURLPath` percent-encodes unescaped `%` and URL-unsafe/control characters before
  constructing `asset://` URLs so neither JavaScript `new URL(...)` nor Swift `URL(string:)`
  can misparse or fail open. On the Swift side, `AssetURLPolicy.boundedRegularFileBytes`
  opens local assets via component-wise `openat(..., O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)`
  walks with `O_NONBLOCK` FIFO protection, `S_IFREG` checks, and strict byte bounds, closing
  symlink-swap TOCTOU races alongside component-wise `AssetContainment.canonical`.
- **Non-math HTML export omitting KaTeX CSS & 20 `.woff2` fonts (`preview-src/src/index.ts`, `export-html.ts`, `Packages/PreviewKit/Sources/PreviewKit/ExportResources.swift`):**
  `exportBundledCSS()` checks `previewRoot.querySelector(".katex")` and omits
  `__PLAINSONG_KATEX_CSS__` for documents without math, eliminating KaTeX stylesheet
  bloat and all 20 `.woff2` font discovery/base64 embedding steps during standalone HTML
  export. `ExportResourceResolver` wraps per-image raster decoding in `autoreleasepool`, and
  `ExportFontManifest` caches base64 font data URIs under `OSAllocatedUnfairLock`.
- **O(N log N) PDF/Print page planner & zero-JSON bridge consolidation (`Packages/PreviewKit/Sources/PreviewKit/ExportPDFPagePlanner.swift`, `BridgeMessage.swift`):**
  Rewrote variable-height, per-page-width pagination in `PDFPagePlannerCore` around sorted
  span/width-extent binary searches (`lowerBound`) and merged `ExportBridgeMessages.swift`
  into `BridgeMessage.swift` while preserving bridge protocol v9 parity with
  `preview-src/src/bridge.ts`.
- **iOS deferred preview lifecycle (`Packages/PreviewKit/Sources/PreviewKit/PreviewController.swift`, `AppIOS/Composition/IOSProductionComposition.swift`):**
  Retained and integrated `PreviewController(loadImmediately: false, persistentWebsiteData: false)`
  with idempotent `activate()`, keeping source-only iOS sessions free of WebKit initial
  page navigation and persistent disk website-data growth
  (`docs/decisions/2026-12-28-ios-preview-deferred-lifecycle.md`).

### 4. Workspace & App Shells (`WorkspaceKit`, `WorkspaceKitIOS`, `App`, `AppIOS`)

- **`getattrlistbulk` scanning & 3-syscall parallel slab-cached search (`Packages/WorkspaceKit/Sources/WorkspaceKit/WorkspaceDirectoryScanner.swift`, `WorkspaceAnchoredIO.swift`, `WorkspaceSearchService.swift`, `WorkspaceSearchCache.swift`):**
  - `BulkDirectoryWalker` enumerates directories with Darwin `getattrlistbulk` and
    `openat(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` traversal, falling back
    cleanly on `ENOTSUP`/`EINVAL`.
  - `WorkspaceAnchoredFileSystem.fastReadOnly` uses Darwin's kernel-atomic `O_NOFOLLOW_ANY`
    flag to perform anchored read-only search opens in 3 syscalls (`openat` + `fstat` +
    `read`/`fstat`) without sacrificing symlink containment or stability checks.
  - `WorkspaceSearchService` pairs parallel worker batches with `WorkspaceSearchCache`
    (32 MiB bounded slab cache keyed by `(rootAuthority, workspaceGeneration)`) and
    `RawUTF8Prefilter` (8-byte unaligned ASCII/UTF-8 validator + `Darwin.memmem` /
    case-folding byte prefilter), avoiding `String` decoding on non-matching files.
- **Shared durable primitives in `WorkspaceKit` (`WorkspaceAnchoredImageWriter.swift`, `DurablePlistStore.swift`):**
  Extracted root-anchored atomic image publishing (`WorkspaceAnchoredImageWriter`:
  `O_CREAT | O_EXCL` staging + `fsync` + `renameatx_np` + verified rollback) and atomic
  `<lowercase-uuid>.plist` persistence (`DurablePlistStore`: `ATTR_CMN_NAME` exact-case
  validation, `O_NOFOLLOW`, `EINTR`-safe write + `fsync`, directory durability, and
  quarantine). Migrating `App/EditorImageAssetCoordinator.swift`, `App/AppState+ImageAssets.swift`,
  and `App/WorkspaceMutationRecoveryStores.swift` onto these shared primitives eliminated
  thousands of lines of duplicated POSIX/recovery code.
- **Consolidated `WorkspaceKitIOS` (`Packages/WorkspaceKitIOS/Sources/WorkspaceKitIOS/`):**
  Consolidated `IOSWorkspaceAccessService`, `IOSUIDocumentStore`, and
  `IOSDocumentRecoveryStore` from 46 → 14 files (−45.0% LOC), closing 18 coordination,
  bookmark/grant, and recovery edge cases (`IOS1`–`IOS18`) while keeping all three frozen C0
  contract files byte-identical.
- **O(1) `ManagedSessionTable` (`App/AppDocumentRegistry.swift`, `App/WindowState.swift`):**
  Replaced ~24 scattered per-session and per-URL parallel dictionaries and forwarding
  projections with `ManagedSessionTable` (`ManagedSessionRecord` keyed by `ObjectIdentifier`
  and `ManagedURLRecord` keyed by `URL`, with automatic empty-record pruning), while
  preserving `WindowState`, `WorkspaceRootContext`, and `AppDocumentRegistry` boundaries
  and the `App/AppState+ExportAppPrivateRoot.swift` / `App/ExportHTMLOperation.swift`
  sandbox/layering seams.
- **Event-driven focus arbitration & unified AppKit view bridges (`App/Views/EditorFindBar.swift`, `App/Views/WorkspaceChromeViews.swift`):**
  Consolidated Find/Search focus settlement into `AppKitFocusCoordinator.settle(...)`
  (driven by `NSWindow.didBecomeKeyNotification` with a bounded exponential-backoff timer
  fallback), unified window attachment/key observation behind `WindowAttachmentProbeView`
  and `WindowKeyStateTracker`, and replaced repetitive single-use `NSViewRepresentable`
  wrappers with generic `NSViewBox<V: NSView>`.
- **iOS O(1) keystroke projection fast path (`AppIOS/UI/IOSChromeProjection.swift`, `AppIOS/UI/IOSShellSceneState.swift`):**
  `IOSShellWorkspaceProjection.matches(_:_:)` short-circuits in O(1) when
  `lhs.requestID == rhs.requestID` (with matching workspace identity and access generation),
  eliminating recursive workspace-entry tree walks on every keystroke while fixing 29 iOS
  shell/lifecycle bugs (`APP1`–`APP29`).

---

## Unlimited-Time Technical Re-Evaluation — Strategic Alternatives Evaluated & Deferred

Even without a near-term schedule constraint, four larger structural rewrites were
explicitly evaluated against Plainsong's product goals, performance budgets, licensing
constraints, and maintenance cost. Each is deferred or rejected with explicit revisit
triggers for the maintainer.

### Option A: Replace `STTextView` 2.3.10 with native `NSTextView` (TextKit 2)

- **Case for replacing:**
  - Eliminates Plainsong's sole third-party GPLv3 dependency (currently forcing GPL-3.0-or-later
    on the macOS app; `docs/decisions/2026-11-06-gpl-3.0-or-later-license.md`).
  - Grants direct ownership of `NSTextLayoutManager.delegate` and custom
    `NSTextLayoutFragment` subclasses, avoiding the delegate-ownership conflict that forced
    Phase 2 WYSIWYG folding to use `NSTextContentStorageDelegate` paragraph projection
    (`docs/decision-log.md` 2026-06-26).
  - Aligns macOS TextKit 2 patterns more closely with `EditorKitIOS`'s `UITextView`.
  - Removes long-term drift risk from pinning `STTextView` at 2.3.10.
- **Case against replacing now:**
  - Requires re-implementing and re-stabilizing `STTextView`'s async completion popover,
    TextKit 2 viewport/selection/line-height-multiple behavior, and every AppKit
    `NSTextInputClient` / Traditional Chinese Zhuyin IME edge case already hardened in
    `MarkdownSTTextView` and covered by opt-in physical IME gates.
  - Carries a multi-week stabilization surface with high regression risk on the `< 16 ms`
    typing gate (§12) and zero immediate user-visible latency benefit now that
    `EditorLineNumberGutterView`, direct coordinator highlighting, `EditorFontPalette`, and
    `EditorTextElementCacheTrimmer` already bypass `STTextView`'s historical bottlenecks.
- **Decision:** **Deferred.** Keep `STTextView` isolated strictly inside `EditorKit` behind
  `MarkdownEditorView` (zero `STTextView` imports in `App/` or `MarkdownCore/`).
- **Revisit trigger:** Re-open if (1) GPL-3.0-or-later becomes a distribution blocker for a
  future license/App Store strategy, (2) a macOS release breaks `STTextView` 2.3.10's
  TextKit 2 internals, or (3) Phase 2 WYSIWYG code-block/table framing requires direct
  `NSTextLayoutFragment` ownership that paragraph projection cannot cleanly support.

### Option B: Replace `WKWebView` + JS preview with native Swift / CoreText / `swift-markdown`

- **Case for replacing:**
  - Eliminates OS-managed WebKit helper processes (WebContent, Networking, GPU), cutting
    total system memory overhead and cold preview boot latency.
  - Removes the Node/esbuild build pipeline and eliminates browser-class attack surfaces
    (CSP, `WKContentRuleList`, CSS sanitization, HTML export DOM cloning).
- **Case against replacing now:**
  - Plainsong's locked product requirements (§1, §7, §9) include MDX JSX/ESM parsing and
    placeholder cards (`remark-mdx`), publication-grade LaTeX math (`KaTeX`), interactive
    diagram rendering (`Mermaid`), glass/dark CSS theming, and WYSIWYG-identical standalone
    HTML + paginated PDF/Print export.
  - Re-building MDX AST parsing, TeX math layout, Mermaid graph/sequence/state/ER SVG
    layout, CSS layout/tables, and print pagination in CoreText/Swift would add tens of
    thousands of lines of complex rendering code and still trail web-standard fidelity.
  - The overhaul's `fast-markdown.ts` fast path, `SegmentedRenderer` + incremental DOM
    patching, non-math KaTeX CSS/font omission, lazy `mermaid.js` injection, and iOS
    deferred `PreviewController(loadImmediately: false, persistentWebsiteData: false)`
    capture most of the real-world latency and memory wins at ~1/10th the engineering and
    maintenance cost.
- **Decision:** **Deferred.** Keep the local offline `WKWebView` + `preview-src` pipeline
  strictly behind `PreviewKit` and the versioned bridge (`BridgeMessage.swift` ↔
  `bridge.ts`).
- **Revisit trigger:** Only if a separate reader/lightweight product tier explicitly drops
  MDX/Mermaid/KaTeX parity or Apple introduces first-party math/diagram layout primitives
  that match KaTeX and HTML/PDF export fidelity.

### Option C: Merge `WorkspaceKit` (macOS POSIX fd-anchored) and `WorkspaceKitIOS` (`UIDocument` / `NSFileCoordinator`)

- **Case for merging:**
  - Fewer SPM packages and a single workspace abstraction surface across macOS and iOS.
- **Case against merging:**
  - The two platforms implement fundamentally different file-system security and durability
    models: macOS `WorkspaceKit` anchors every read, scan, save, trash, and image write on
    POSIX directory descriptors (`openat`, `O_NOFOLLOW`, `O_NOFOLLOW_ANY`, `getattrlistbulk`,
    `renameatx_np`, `fsync`, `FSEventStream`) to defend against local symlink-swap TOCTOU
    races under APFS sandbox grants; iOS `WorkspaceKitIOS` coordinates cloud-backed
    `UIDocument` / `NSFileCoordinator` / `NSFilePresenter` access, FileProvider offline and
    downloading availability states, and `NSFileVersion` conflict resolution behind frozen
    C0 contracts (`docs/ios/contracts.md`).
  - Everything genuinely platform-independent (pure tree structures, path normalization,
    snapshot reconciliation, document sessions, frontmatter, search matching, syntax
    parsing) is already shared in `WorkspaceCore`, `MarkdownCore`, and `SyntaxKit`. Merging
    the platform I/O engines would replace clean package separation with `#if os(macOS)` /
    `#if os(iOS)` conditionals and risk coupling iOS builds to Darwin-only local-disk
    assumptions or breaking frozen C0 contract boundaries.
- **Decision:** **Rejected (keep split).** Maintain the three-tier split (`WorkspaceCore`
  shared pure core; `WorkspaceKit` macOS POSIX engine; `WorkspaceKitIOS` iOS Files/iCloud
  engine).

### Option D: Adopt TCA / Redux instead of native `AppDocumentRegistry` + `ManagedSessionTable`

- **Case for TCA / Redux:**
  - Standardized unidirectional state reduction, exhaustive effect testing, and built-in
    cancellable effect lifecycles.
- **Case against adopting:**
  - Adds a large third-party Swift package dependency (violating §2's short-dependency
    policy) and macro/compile-time overhead across the app target.
  - Unidirectional value-state copying and store observation diffing add avoidable work on
    the `< 16 ms` typing path and fight AppKit's reference-based responder chain, weak
    `NSWindow` routing (`KeyWindowRouter`), `SecurityScopedResourceAccess` lifetimes, and
    direct `NSTextStorage` coordination.
  - Native Swift `@MainActor` `AppDocumentRegistry` + `ManagedSessionTable` + `WindowState`
    paired with pure value-typed planners in `MarkdownCore` reduced `App/` by **−60.2%**
    (40,979 → 16,291 LOC) while keeping O(1) state updates completely off the SwiftUI
    keystroke redraw path and preserving deterministic unit/hosted testability.
- **Decision:** **Rejected.** Keep native `@MainActor` containers + `ManagedSessionTable` +
  pure `MarkdownCore` planners.

---

## Verification & Related Records

- **Static, boundary, and change-contract gates:** Verified on `HEAD` with
  `python3 -m unittest discover -s Scripts/ci/tests` (`test_change_contracts.py` and
  `test_ci_coverage.py` passing), `git diff --stat -- docs/decision-log.md docs/perf-log.md`
  = 0 bytes, and all cited symbols/file paths audited directly against `HEAD`.
- **Companion documentation:** Outdated internal filenames and symbol names in
  `project-reference.md` were updated surgically in the same commit (§17.13) without
  altering any invariant or rule.
- **Release performance gates:** Independent Release benchmark evidence against
  `0ee9e8bb` for all five gates in `docs/release-performance.md` is recorded separately in
  `docs/perf/` once the isolated Release benchmark pass completes (§17.8).
- **Extends / builds on:** `2026-12-28-ios-preview-deferred-lifecycle.md`,
  `2026-12-06-source-reconciliation.md`, `2026-12-04-agent-root-and-project-reference.md`,
  and `docs/decision-log.md` (2026-06-12 STTextView and WKWebView/unified choices).
