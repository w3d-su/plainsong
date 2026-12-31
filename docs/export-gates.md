# Phase 3 Export (HTML / PDF / Print) — Gate Specification

> **Status: E0 mechanism gate closed as GO (paginated). Owner signed off D3–D5 on
> 2026-08-13 using the specified defaults (D4 page model is the E0 paginated fallback).
> PR C landed the static-document skeleton. PR D closes E2–E3 and the HTML portion of
> E4; E1 stays partial. PR E lands the headless one-shot WorkspaceKit artifact writer
> (writer-level E6 bullets except the sibling bullet, and the E9 dependency bullet; the
> E6 bullets are reopened below by the D5 amendment).
> The rest of E5–E9 remains open. PR D's review fixes add an optional `dataURIFrom`
> reference to resource outcomes in protocol v8. The
> [line-break payload](decisions/2026-12-06-preview-line-breaks.md) followed in v9.
> D5 amended 2026-09-29: PR F Phase A's owner smoke proved that a leaf-only save-panel
> grant cannot open the chosen folder (`parentAuthorityUnavailable` on `~/Desktop` and
> `~/Documents`). Staging moves to a same-device item-replacement directory with
> exact-leaf publication, proven by an owner-run DEBUG probe. The E6 mechanism bullets
> proven against the retired parent-anchored writer, including the ownership inspection
> (which is parent-descriptor-derived), were reopened for PR E2, and PR F waits for E2.
> PR E2 (2026-09-30) replaces the writer with the amended-D5 leaf-path writer and moves the
> ownership inspection to leaf-path metadata; it re-proves every reopened E6 bullet and the
> rewritten sibling bullet. The leaf-grant bullet (PR F's owner smoke) and the
> fresh-panel-URL bullet (PR F) stay open.
> PR F Phase B (2026-10-01) closes E1 and the automated HTML portions of E4/E7/E8.
> E6's real-panel/leaf-grant owner smoke, keyboard-only acceptance, PDF/Print portions,
> and E9 performance remain open. Owner checklist and exact test/measurement commands:
> `docs/export-html-phase-b-checklist.md`.
> PR G (2026-10-06) adds Export as PDF… and Print… on F's snapshot and offscreen
> controller. Owner decision: export-only overflow expansion, then one uniform scale
> of the whole capture only when the contained width exceeds 14,400 pt. Print uses the
> same expansion and `NSPrintInfo` horizontal fit. The real print panel, Powerbox
> smoke, keyboard/VoiceOver, and idle PDF timing stay open. See
> `docs/export-pdf-print-checklist.md`.
> PR G continuation (2026-10-07) implements the amended D4: A1 variable-height
> pagination, PDF-space scaling, and B1 printing of the captured PDF through the
> standard panel — which required `com.apple.security.print` — with File › Print…
> on ⌘P. PR G continuation (2026-10-08) implements the per-page owner decision:
> each page gets its own width and, for PDF, its own scale — one wide element no
> longer shrinks every page, and a shrunk page warns instead of failing; Print's
> paper aspect becomes a soft page budget, so a tall image or diagram extends one
> page (scaled to fit at print) instead of erroring. Real panel/Powerbox,
> keyboard/VoiceOver, and idle PDF timing stay open. On 2026-11-17 hosted tests on
> the written output check E3's kitchen-sink bullet and E5's shared-snapshot bullet,
> and `main`'s full CI run checks E9's regression bullet. On 2026-11-28 the owner
> closed E9's typing item with an exception for PDF's failed G2 first-keystroke clause.
> That day's real-panel smoke closed E6's fresh-panel-URL bullet and E7's panel-defaults
> bullet. The owner decided E6's external volume-root case on 2026-11-29 (D5) and #318
> refuses it. E6's leaf-grant box and the E7 keyboard/VoiceOver checks remain open.**
> Precedent:
> PR #45 and PR #95. Every E0–E9 checkbox may be checked only with named test evidence
> or an owner-recorded result in the same commit.

Created 2026-07-29 as a Phase 3 export candidate from `project-reference.md` §14. See `project-reference.md`
§7 (preview and bridge), §11 (themes), §17.5 (bridge mirroring), the PR #24/#27
asset-security Decision Log entry, and the PR #84/#85 retained-authority decisions.

## 1. Outcome

Ship a layout-independent export path for the current Markdown or MDX document:

- **Export as HTML…** writes one self-contained, static HTML file representing the
  completed, sanitized preview.
- **Export as PDF…** silently generates PDF bytes from the same completed render, then
  writes them to a user-selected destination. It does not show a print panel.
- **Print…** presents the standard macOS print panel for the same completed render.
- Source-only, source+preview, and Experimental WYSIWYG produce the same exported
  document. Export never depends on whether the visible preview is currently mounted or
  laid out.
- Export never changes source text, dirty state, the saved baseline, document identity,
  the visible preview's scroll position, or workspace/session authority.

## 2. Export baseline

These statements describe the current `main` implementation. They are not export
capabilities:

| Observation | Evidence |
|---|---|
| `PreviewController` exposes its `webView` plus observe/render, scroll, theme, remote-image preference, and workspace-asset-root operations. There is no HTML, PDF, Print, or save-panel export path today. | `Packages/PreviewKit/Sources/PreviewKit/PreviewController.swift` |
| A render-completion callback exists only as an internal observer. On a successful render, JS posts `renderComplete` after DOM patching, highlight.js, and awaited Mermaid rendering; Swift stale-drops older render IDs. The MDX-error branch also posts `renderComplete` while retaining stale last-good DOM, so this message alone is **not** a success or export-readiness signal. | `PreviewController.swift`; `preview-src/src/index.ts` |
| The bridge is protocol **v5** with exactly **8** ordered messages: `ready`, `render`, `renderComplete`, `scrollToLine`, `previewScrolled`, `linkClicked`, `checkboxToggled`, and `setTheme`. | `BridgeMessage.swift`; `preview-src/src/bridge.ts` |
| File menu commands live in `App/PlainsongCommands.swift`: New/Open/Open Recent use `CommandGroup(replacing: .newItem)` and Save uses `CommandGroup(replacing: .saveItem)`. There is no export or Print command there today. | `App/PlainsongCommands.swift` |
| Preview-relative images are rewritten to `asset://`. Under the PR #24/#27 policy, resolution must stay inside the allowed root (including symlink containment), and only PNG, JPEG, GIF, or WebP assets of at most **10 MiB each** are served. SVG and other active/ambiguous formats are rejected. | `project-reference.md` §7.1 and Decision Log; `AssetURLSchemeHandler.swift`; `AssetURLResolver.swift` |

The baseline does **not** establish that a hidden or zero-sized WebView can lay out a
complete document, that `renderComplete` is sufficient for PDF capture, or that PDF
generation returns usable bytes. E0 exists to answer those questions before production
work.

## 3. Decisions Fixed by This Specification

| ID | Fixed choice | Owner sign-off before implementation |
|---|---|---|
| **D1** | Dedicated offscreen `PreviewController`; await its matching `renderComplete`; never export from the visible WebView. | No separate product sign-off. E0 evidence is still blocking. |
| **D2** | Typed protocol-v6 export request/result; no undocumented `evaluateJavaScript` read of `outerHTML`. | No separate product sign-off; this follows `project-reference.md` §17.5. |
| **D3** | One self-contained HTML file with bounded raster `data:` URIs and deterministic omission placeholders. | **Required.** |
| **D4** | Both silent **Export as PDF…** and panel-based **Print…**, using different WebKit APIs. | **Required.** |
| **D5** | One-shot `NSSavePanel` destination, deliberately outside the retained workspace-file write path. Staging and publication mechanism amended 2026-09-29: same-device item-replacement staging plus exact-leaf publication. | **Required.** The amendment needs owner approval of its docs PR. |

**Owner sign-off 2026-08-13:** D3, D4, and D5 are accepted as specified. D4’s v1 page
model is the E0-recorded fixed-height pagination, not a continuous page. This unlocks
implementation PR C; it is not itself a product-surface change. Silence, implementation
activity, or a green CI run remains insufficient for any later change to these choices.

### D1 — Export source: dedicated offscreen preview

**Choice:** Create a dedicated offscreen `PreviewController` for each export operation.
Capture the exact current source, file kind, base directory / workspace asset root, and
resolved built-in preview theme at invocation. Before its first render, force that
controller's remote-image setting to `false`, regardless of the user's live-preview
preference; render the snapshot; then await `renderComplete` for that controller's exact
`renderID`. `renderComplete` is necessary but not sufficient: before HTML, PDF, or Print
may capture, the protocol-v6 shared export-ready barrier in D2 must also report correlated
success for the current DOM. The export controller must never read from, scroll, resize,
re-theme, or otherwise disturb the visible preview WebView.

The sole pre-protocol exception is E0's non-user-facing diagnostic PDF call after exact
`renderComplete`. It may prove only that WebKit can return full-content bytes from the
offscreen geometry; it is not a production export path, cannot be reachable from App or
write a destination, and closes no readiness/resource gate. Once protocol v6 exists,
every production HTML/PDF/Print capture requires the shared barrier.

**Rationale:**

- Source-only and Experimental WYSIWYG may leave the on-screen preview unmounted or
  unlaid-out.
- A visible source+preview WebView may be between renders or carry user-owned scroll
  state. Reusing it couples export correctness to transient UI state.
- An isolated controller gives HTML, PDF, and Print one deterministic render source and
  lets cancellation discard the whole operation without restoring UI state.

**Rejected:** Exporting the live on-screen WebView. It cannot satisfy layout-mode parity
and creates an avoidable scroll/appearance race.

**Gate consequence:** If E0 cannot prove an offscreen completed render plus usable PDF
bytes, implementation stops. Do not fall back to the visible WebView; amend this spec and
the Decision Log first.

### D2 — HTML acquisition: bridge protocol v6

**Choice:** Add one typed export operation to the bridge as a correlated, multi-round
request/result pair:

- Swift → JS: `exportHTML` with an export request ID, the completed `renderID`, and a
  typed discovery or finalization phase, and an optional parsed frontmatter `documentTitle`.
- JS → Swift: `exportHTMLResult` with the same IDs and one typed state:
  `resourcesNeeded`, `ready(html)`, or `failed`.

This makes protocol v6 contain 10 ordered message names. The implementation commit must
change `BridgeMessage.swift` and `preview-src/src/bridge.ts` together, bump
`PROTOCOL_VERSION` to 6, regenerate the committed preview bundle with
`make preview-bundle`, and update protocol tests in that same commit, as required by
`project-reference.md` §17.5.

During discovery, JS reports the exact `asset://` references and manifest-known bundled
font resources needed by the completed DOM. PreviewKit—not JS—resolves local images
through the existing containment/type/size policy, reads bundled fonts, and sends a
typed data-URI or omission outcome back in the finalization phase. The same two message
names carry every round; no extra unversioned callback is allowed.

`ready(html)` is the shared export-ready barrier for **all three** output paths. It may be
sent only when:

1. the requested `renderID` is still current and represents a successful render (not
   MDX stale/error state);
2. D3 allow/omit outcomes have been applied to both the live offscreen export DOM and
   the static-document clone;
3. Mermaid has completed, `document.fonts.ready` has settled, and every retained image
   has decoded or been replaced by its omission placeholder; and
4. the complete static document passes D3's size, CSP, and URL-sink checks.

PDF and Print capture the finalized live offscreen DOM only after this same barrier.
The returned HTML is a deliberately constructed static document, not an incidental DOM
dump. JS receives no filesystem authority and performs no export-time network fetch.
E0's earlier diagnostic PDF-byte probe is the narrow feasibility exception defined in
D1; it cannot be promoted or connected to a product surface without this barrier.

**Rationale:** Export is a versioned cross-layer capability with correlation, failure,
and stale-result semantics. Keeping it in the typed protocol makes Swift/TypeScript drift
testable and reviewable.

**Rejected:** Calling `evaluateJavaScript` to read
`document.documentElement.outerHTML`. That bypasses the documented protocol, has no typed
failure/staleness contract, and would serialize live bridge/runtime state rather than the
v1 static-export contract.

### D3 — HTML asset and styling policy

**Choice:** HTML export is one portable, offline file. It creates no sibling asset
directory and depends on no relative file path or remote request.

#### Images

| Input | Exported result |
|---|---|
| Contained local PNG/JPEG/GIF/WebP, actual bytes ≤ 10 MiB | Inline as a MIME-correct `data:` URI after the existing `asset://` containment/type/size policy accepts and reads it. |
| Authored `data:` image | Keep only after decoding proves an allowlisted raster MIME and decoded payload ≤ 10 MiB; serialize a normalized `data:` URI. |
| SVG, unsupported format, oversize, missing/unreadable file, path/symlink escape, or remote `http(s)` image (even when live-preview remote images are enabled) | Remove every network/path-bearing `src` and replace the image with an inert, escaped, visible and accessible alt-text placeholder. Empty alt uses the deterministic label `Image unavailable in export`. Export continues; it never silently embeds or links the rejected image. |

The 10 MiB limit is per image and is the existing PR #24/#27 boundary. Self-contained
export adds two aggregate v1 limits:

- at most **32 MiB** of distinct decoded raster payload may be retained for one
  operation; repeated references to the same accepted asset count once here; and
- the complete serialized HTML document is at most **64 MiB UTF-8**, including every
  repeated base64 occurrence, embedded CSS, and fonts.

Resources are visited in stable document order. An otherwise eligible image whose
occurrence would cross either limit becomes the same inert placeholder with the reason
`Export image size limit`; later images remain independently eligible if they fit.
If source/markup/styles/fonts without optional images already exceed 64 MiB, the whole
export fails before any destination write. A future change to any per-image or aggregate
limit needs measured evidence, owner sign-off, and a Decision Log entry.

#### Document title

The static `<title>` uses the non-empty MarkdownCore-parsed frontmatter `title`,
otherwise the first document heading (`h1`–`h6` in document order, excluding headings
inside MDX component cards), otherwise `Untitled`. Frontmatter remains absent from the
body. Swift sends the optional frontmatter title in both v6 export rounds; JS retains
that discovery value while choosing the rendered-heading fallback.

#### Rendered styling

- Embed the resolved current built-in preview-theme CSS, MDX-placeholder styles, and
  print rules in the HTML. `system` is resolved to the current appearance at export time
  so the file does not change theme later.
- Serialize post-highlight highlight.js markup and embed its bundled theme CSS. No
  highlight.js runtime is exported.
- Serialize KaTeX markup, embed its bundled CSS, and inline only the app-bundled,
  manifest-known KaTeX fonts as font `data:` resources. User-controlled font paths are
  not accepted.
- Serialize SVG generated by bundled KaTeX or Mermaid after the export-ready barrier,
  with resolved theme styling. These exceptions are only for SVG generated by bundled
  renderers from sanitized preview content; user-authored SVG remains rejected.
- Remove bridge hooks, runtime scripts, inline event handlers, and checkbox writeback.
  Task checkboxes remain visible but inert.
- Emit a restrictive export CSP:
  `default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:;
  font-src data:; connect-src 'none'; media-src 'none'; object-src 'none';
  frame-src 'none'; base-uri 'none'; form-action 'none'`.
- Revalidate every URL-bearing HTML/SVG attribute and CSS `url(...)`. Images may use only
  accepted `data:image/...`; fonts only manifest-known `data:font/...`; generated SVG
  may use same-document `#fragment` references; ordinary links may retain only
  `http:`, `https:`, `mailto:`, or same-document fragments. Remove relative, `file:`,
  `asset:`, `javascript:`, other `data:`, external SVG, form, frame, object, and media
  targets.

**Rationale:** One file is portable, works offline, requires exactly one user-authorized
write, and cannot retain `asset://`, workspace paths, or remote dependencies.

**Rejected:**

- A sibling assets folder: it expands one user choice into multi-file namespace writes,
  partial-failure cleanup, collision rules, and relocation semantics.
- Relative paths: they leak workspace coupling and usually break when the HTML file
  moves.
- Fetching remote images: it makes export network-dependent and bypasses the local
  raster/containment policy.

**Owner sign-off:** Required because portability, output size, deterministic omission,
and static-theme fidelity are user-visible product choices.

### D4 — PDF and Print are separate paths

**Choice:** Ship both workflows from the same completed offscreen render:

- **Export as PDF…** uses the `WKWebView.createPDF(configuration:)` API family (the
  current Swift concurrency overlay is `pdf(configuration:)`) to obtain PDF `Data`.
  After a one-shot `NSSavePanel` selection, Plainsong writes those bytes without showing
  the print panel.
- **Print…** obtains `printOperation(with:)` from the offscreen WebView and runs the
  standard macOS print panel. It does not preflight through `NSSavePanel`; system print
  destinations, including the panel's PDF actions, remain owned by AppKit.

Both paths must wait for the exact render and export resources (images, fonts, KaTeX,
highlighting, and Mermaid) to settle through D2's shared barrier. D3 allow/omit,
aggregate-size, CSP, and URL-sink decisions apply to the offscreen DOM before either API
runs, so PDF/Print cannot include a remote or rejected image. Neither may use the visible
preview.

**PDF page model:** v1 Export as PDF targets one continuous full-document page. After the
offscreen WebView receives a nonzero export viewport and completes layout,
`WKPDFConfiguration.rect` covers the exact full scrollable content bounds from the first
through last sentinel. Print remains paper-paginated by `NSPrintInfo` and the standard
panel. The two paths must have equivalent content/theme/assets, not identical page
breaks.

A continuous page is **not assumed reachable for every document**. PDF's default user
space caps one page at **14,400 units (200 inches) per side**. A long-form post — the
primary Plainsong use case — reaches that laid-out height well before
`Fixtures/perf-100kb.md` does, so this is a mainline case, not an edge case. E0 must
measure a fixture whose laid-out content height **exceeds 14,400 pt** and record what
WebKit actually does at and beyond that bound: clip, scale, fail, or emit an invalid page
box.

**Conditional fallback, fixed here so an E0 NO-GO does not block PR G on a fresh
decision:** if the continuous page proves unreachable or unusable past that bound, Export
as PDF paginates at a fixed page height at or below the platform maximum, with no content
duplicated or dropped across breaks. Every other D4 term is unchanged: it still uses
`createPDF`, still shows no print panel, and still captures the same barrier-completed
offscreen render, so the signed-off two-surface product contract is preserved. Do not
silently switch silent export to `printOperation`, and do not quietly narrow the export to
whatever happens to fit. If neither the continuous page nor fixed-height pagination is
achievable, stop and amend D4 before implementation.

**Rationale:** `createPDF` is the deterministic byte-producing API for an app-owned PDF
artifact; `printOperation(with:)` is the native user-controlled printing workflow. One
cannot substitute for the other's product contract.

**Rejected:** Using `printOperation(with:)` for silent PDF export (it makes an app-owned
artifact depend on panel interaction), and shipping only PDF export with no Print path
(it omits the standard macOS workflow).

**Owner sign-off:** Required because this fixes two File-menu surfaces and their distinct
interaction models. Signed off 2026-08-13 for the two workflows and the paginated page
model.

**Owner decision 2026-10-06 (horizontal overflow):** Export as PDF… and Print… apply
export-only CSS on the dedicated offscreen controller so tables, code, display math, and
Mermaid draw their overflow instead of scrolling inside the preview viewport. The live
preview style is unchanged. If that contained width exceeds 14,400 pt, PDF applies one
uniform zoom to the whole capture before pagination; the zoom is not per element.
Pagination then uses the post-scale block bounds and the E0 fixed-height plan. Print
uses the same expansion, then `NSPrintInfo.horizontalPagination = .fit` for the paper
width. The standard print panel stays visible, including its scaling control, and
Plainsong does not write a file for a system or panel PDF destination. (Historical,
not reproduced (2026-10-07/08): this paragraph recorded that a layout wider than
about 14,000 pt terminates the WebKit process at full-size measurement, which is why
the zoom was chosen from the contained scroll width before expansion; the
termination did not reproduce at measurement under A1 or the per-page-width path,
but it did reproduce on 2026-10-09 from over-tall wide captures — `WKWebView.pdf`
dies when one rect's raster area nears 2³⁰ px — and is fixed by the flat 14,400 CSS
pt height cap, the 2²⁹ px capture-area budget, and run isolation — see the
2026-10-07 amendment, the 2026-10-08 decision, and the 2026-10-09 E1 decision
below.) PDF remains panel-first, matching
Export as HTML…. Print renders first because the panel paginates that completed render.

**Amended 2026-10-07 (A1 page plan; B1 print path).** Two implementation choices made
under the same sign-off replace the pieces above that proved unworkable; every other D4
term stands — same completed offscreen render, same barrier, `createPDF` for the app-owned
artifact, a real standard panel for Print, no destination write for system or panel PDF
destinations, panel-first PDF.

- **A1 — variable-height pagination replaces the E0 fixed-height plan.** After the
  export-only overflow style settles full-size geometry, the export controller measures
  every *unsplittable span* in document coordinates: each atomic box (image, SVG, media,
  control, rule, table row, KaTeX, Mermaid) and each line box
  (`Range.getClientRects` over non-whitespace text nodes). A safe break is any vertical
  position not strictly inside a merged unsplittable interval; gaps between blocks,
  items, rows, and lines fall out of the complement with no container classification.
  `ExportPDFPagePlanner.plan` ends each page at the last safe break within a CSS-point
  budget of a flat 14,400 for PDF — lowered further when the page's own width would
  push its capture raster past `captureAreaBudget` (2²⁹ px; see the 2026-10-09/10
  owner decisions below) — and, for Print, additionally the paper imageable
  `width × aspect`. Spans that merely touch keep their shared edge; only an
  overlap
  greater than 0.5 pt merges. One unbreakable run taller than the budget fails typed:
  `oversizeAtomicBox` with its CSS height past the 14,400 pt user-space cap,
  `oversizeCaptureArea` with its CSS width and height when only the raster area
  overflows. Fixed/sticky/transformed/floated
  elements are reported as offenders; a planned break that would cross one fails typed
  (`break-crosses-positioned-content`) rather than slicing it — this is the A1 design
  stop referenced from `ExportPDFMeasurement`. Capture then runs at full size, one
  `pdf(configuration:)` call per planned rect, and `ExportPDFPageJoiner` concatenates
  the pieces through `CGContext` PDF pages. When the contained width exceeds 14,400 pt
  the joiner scales media boxes and drawing in PDF space — uniformly at this step
  (`uniformScale`; per page by `pageScale` since 2026-10-08), so
  text stays vector and extractable and every page stays inside the default user space.
  This replaces the recorded "uniform zoom before pagination": no WebKit zoom is
  applied, and the 14,000 pt termination claim that motivated it is revised — under A1
  the hosted suite measures and captures a contained width greater than 20,000 pt at
  full size (`testOverMaximumWidthScalesInPDFSpaceWithEveryColumnOnce`). Width alone
  does not terminate; the 2026-10-09 probing brackets `WKWebView.pdf` at a ~2³⁰ px²
  per-rect raster bound instead, which `captureAreaBudget` halves for safety.
- **B1 — Print prints the captured PDF, not `printOperation(with:)`.** Print renders
  the same snapshot in the light theme (paper is white and dark backgrounds are not
  printed; PDF keeps the invocation theme), plans pages bounded by the paper's
  imageable aspect, and presents `PDFDocument.printOperation(for:scalingMode:
  autoRotate:)` with `.pageScaleToFit` through `runModal` on the document window. The
  standard panel stays fully visible, including its scaling control. The sandbox gains
  `com.apple.security.print`: without it a sandboxed build cannot enumerate CUPS
  destinations and `runModal` raises the system no-printers alert for users exactly as
  it did in hosted testing. A completed print reports no banner, and File › Print…
  carries ⌘P — the command replaces the system `.printItem` group, whose Page Setup…
  item is dropped because the standard panel owns paper changes.
  **Documented limitation:** pages are planned for the imageable aspect captured when
  the panel opens. If the user changes paper size or orientation in the panel, the
  pre-planned pages scale to fit and may show extra margins; re-planning on panel
  changes is out of scope.

**Owner decision 2026-10-08 (per-page width and scale; soft Print aspect).** One wide
element must not shrink every page, and Print must not refuse an image or diagram
taller than one paper page. Under the same sign-off:

- **Every page gets its own width — for PDF and Print.** The measurement JS also
  returns the baseline width (the `#preview-root` border edge after the settle,
  padding included) and the right edge of every element or line box that overflows
  the root's content box. `ExportPDFPagePlanner.plan` gives each page the maximum
  right edge of the content intersecting its vertical span, never below the baseline
  and never above the settled content width. The greedy plan recomputes width as the
  page's span grows: width only increases through the finite set {baseline} ∪
  {each overflow edge} ∪ {content width}, so the fixed point terminates, and the
  emitted page's height is bounded by the budget of its final width.
- **Per-page PDF scaling; a shrunk page warns, it does not fail (C2).**
  `uniformScale` is replaced by `pageScale(width)`: a page is scaled in PDF space
  only when its own width exceeds 14,400 pt, and `ExportPDFPageJoiner` applies each
  piece's own factor to its media box and drawing. There is no minimum scale and no
  refusal: a PDF with any scaled page still commits, then posts the
  `exportedWithShrunkPages` warning (accessible, spoken, symbol-plus-text, never
  color-only) naming up to three pages and the smallest percentage with the
  "very wide line or table" advice. Print shows no warning — the panel's preview
  already shows the per-page scaling.
- **The paper aspect is a soft budget for Print.** Each page's height budget is
  `width × aspect` (the orientation-aware `imageablePageBounds` ratio — landscape
  paper plans landscape-shaped pages). When the budgeted break would land inside an
  unbreakable run that already reaches the page top, the page extends to the run's
  end and `.pageScaleToFit` shrinks that one page onto the sheet; only a single
  unbreakable interval past the hard cap still fails typed — `oversizeAtomicBox`
  past 14,400 CSS pt, `oversizeCaptureArea` when only the width-adjusted raster
  budget overflows — for both
  products. The aspect comes from the panel-persisted `NSPrintInfo`: a completed
  print run's paper size and orientation carry to the next Print…; a cancelled run
  changes nothing.

**Owner decision 2026-10-09 (E1 — wide runs; bounded page height; B2 measured
height).** A single wide element must not shrink the prose that shares its pages,
a page's height budget must not grow with its width (a proportional budget let a
wide page absorb an unbounded area and terminate WebContent), and WebKit must never
get a chance to split an over-tall capture off a planned break. Under the same
sign-off:

- **Wide runs are mandatory page boundaries.** An extent whose right edge is
  strictly past the product's wide threshold — `maximumSide` (14,400 pt) for PDF,
  `baseline / printWideFraction` (Print `printWideFraction = 0.9`, so wider than
  ≈1.11 × baseline) — joins a *wide run*: the union of the wide extents' vertical
  spans, merged on overlap or touch, snapped outward to merged-unsplittable-interval
  edges (always safe breaks), clamped to the document, and merged again. Run tops
  and bottoms are mandatory breaks the page loop may end at but never crosses, so
  prose never shares a page with wide content. Inside a run, per-page width growth
  and the soft Print aspect extension work exactly as on 2026-10-08.
- **Every page is at most 14,400 CSS pt tall, capped further by raster area.** The
  hard height budget is a flat `maximumSide`, lowered only when the page's own
  width would push the capture raster past `captureAreaBudget` (2²⁹ px): probing
  brackets `WKWebView.pdf` at a 2³⁰ px per-rect bound, so the budget keeps roughly
  a 2× margin and only affects pages wider than ~37,300 pt. An unbreakable
  interval taller than its page's width-adjusted budget still fails typed as
  `oversizeAtomicBox` with its CSS height. This supersedes the 2026-10-08
  proportional hard budget (`14,400 / pageScale`), which grew without bound.
- **One planned page produces exactly one PDF page.** Each
  `pdf(configuration:)` piece is parsed through `CGPDFDocument`; any count other
  than 1 — or a joined total different from the plan — throws typed
  `pageCountMismatch` rather than emitting a document WebKit split off the plan.
- **Height is measured from content (B2).** The settled height is the maximum
  bottom of any `#preview-root` descendant plus the root's bottom padding and
  border, in document coordinates — never `clientHeight`; the export-only style
  forces `#preview-root { min-height: 0 !important }` so the `100vh` floor cannot
  pin the measure. A trailing planned page intersecting no measured span is
  dropped as a safety net.

**Owner decision 2026-10-10 (G3 — truthful area refusal; X1 gap windows; X2
clipped text).** Under the same sign-off:

- **Gap windows and ownership (D4).** Wide runs are the union of wide extents,
  snapped outward to unsplittable-interval edges; only overlap greater than ε
  merges snapped runs. Whitespace-separated runs keep distinct pages and widths.
  Run tops and bottoms define span-free windows, deduplicated where adjacent runs
  share one. A page is limited by the high edge of the first window whose low edge
  is greater than `top + ε` and never crosses that high edge. Once width settles,
  whitespace ownership is resolved in order: above takes a gap when it fits the
  soft budget; otherwise below takes it when the next interval fits its own hard
  budget; otherwise split at `interval.maxY - hardJ` when it fits the current
  hard budget; otherwise back off to the last eligible interval start; otherwise
  skip the span-free strip to `min(nextInterval.minY, top + hard)`. A span-free
  page slice grows to the next interval's end within its limit and never becomes
  a whitespace-only page.
- **Painted document end.** Spans include atomic boxes and text line boxes only;
  padding, borders and backgrounds are not spans. The measured `paintedBottom`
  and root `bottomInset` (padding plus border) set
  `E = min(contentHeight, max(paintedBottom, lastSpanMaxY))`: pages cover through
  E, excluding root padding below E. A painted tail first fits within the last
  page's soft budget, then backs off to the last interval start, then uses the
  hard budget, and may finally occupy an end-tail sliver page. For stale height,
  `excess = contentHeight - E - bottomInset`; when `excess > 1 pt`,
  `droppedTrailingBlankPages = ceil(excess / softBudget(baseline))`, otherwise
  it is zero. When nothing is painted (E ≤ ε: an empty or frontmatter-only
  document) there is no painted-end evidence, so the plan keeps the single
  content-height page instead of failing as `emptyDocument`.
- **Clipped text is not content width (X2).** A measured right edge is first
  intersected with the padding box of every ancestor whose computed `overflow-x`
  is not `visible` — `hidden`, `clip`, `auto` and `scroll` all clip what is
  painted — up to the export root, and only the clipped edge feeds the wide
  threshold and per-page width. Text an `overflow: hidden` pill hides or
  ellipsizes (`.mdx-esm-placeholder`) can no longer form a wide run; elements
  the export style forces to `overflow: visible` (wide code, tables, math,
  Mermaid) still measure at their painted edge.
- **Only a single unbreakable box over the raster budget is refused (G3).**
  The capture probe observed WebContent termination near a 2³⁰ px² raster; it did
  not establish the underlying failure mechanism. The capture-area budget stays at
  half — 2²⁹ px² — for safety across machines and OS versions. A wide *run* over the budget is split
  into more, shorter pages as before; only a single unbreakable interval whose
  own capture width (including `widePageSlack`) × height exceeds the budget while
  fitting the 14,400 pt side cap
  fails, typed `oversizeCaptureArea(widthPoints:heightPoints:)` in CSS points,
  with a product-aware message naming the box's size in inches and the
  split-it-smaller advice. If the box fits its own area budget, a wider candidate
  page containing leading whitespace does not trigger a refusal; the page is
  emitted at its final content width, using the span-free skip fallback when
  needed. Rejected alternatives: G1 (single boxes up to ~90% of
  the measured limit — leaves no machine margin) and G2 (never refuse, cut the
  box across pages — ships clipped content).

### D5 — One-shot sandbox write path

**Choice:** HTML and PDF exports write exactly one derived artifact to the URL returned
by the current operation's `NSSavePanel`. The grant is one-shot: do not bookmark, cache,
or reuse it for a later export. Print remains owned by `NSPrintOperation` and does not use
this path.

This is a deliberate exception to the retained-authority anchored write path established
by PR #84/#85:

- Workspace Save, Save Copy, rename/move, and recovery mutate or relocate canonical
  editor-owned files whose identity and recovery state must survive asynchronous
  lifecycle changes.
- Export creates a new, derived artifact at a destination the user explicitly authorizes
  for that one operation. It is not a `DocumentSession`, workspace item, saved baseline,
  or recovery authority, so retaining it would expand authority rather than preserve
  correctness.

**Amended 2026-09-29: staging and publication mechanism.** A save-panel grant covers
exactly the chosen leaf path. It is not authority over the leaf's folder. The original
text of this section staged a random sibling file inside the chosen folder through held
no-follow parent descriptors. The owner's PR F Phase A smoke (evidence below) proved that
design unusable outside folders the app already holds: opening the chosen parent is
refused with `parentAuthorityUnavailable` for `~/Desktop` and `~/Documents`, so nothing
can be written there. The operation therefore never opens, enumerates, or creates entries
in the chosen folder, other than publishing the leaf itself:

1. **Staging location.**
   - Stage in `FileManager.url(for: .itemReplacementDirectory, in: .userDomainMask,
     appropriateFor: leaf, create: true)`. This is an operation-private directory that
     Foundation chooses for the destination's volume; on the internal APFS volume it was
     observed inside the app container.
   - Prove it is a directory on the same `st_dev` as the destination:
     - for a confirmed overwrite, compare against the existing leaf;
     - for a new leaf, compare against the metadata of the leaf's parent path. The probe
       observed this metadata read succeed; it is never an open or an enumeration.
   - Read the volume-capability keys from the existing leaf for an overwrite, and from the
     parent URL for a new leaf (querying a missing leaf throws `ENOENT`).
   - Fail closed, before writing any byte, when:
     - the directory is on a different device;
     - the directory is unavailable;
     - the returned directory is the chosen folder or lies inside it (Foundation has a
       fallback that creates a "(A Document Being Saved By …)" folder beside the target);
     - the destination volume does not advertise both exclusive and swap renaming
       (`volumeSupportsExclusiveRenaming` / `volumeSupportsSwapRenaming`).
   - There is no cross-device copy fallback.
   - **Owner decision 2026-11-29: volume roots.** For any volume except the one holding
     the app-private root, Foundation's item-replacement directory is
     `<volume root>/.TemporaryItems/folders.<uid>/TemporaryItems/…`. When the chosen
     folder is that volume's root, merely asking Foundation creates those two shared
     folders in the chosen folder. Such an export could never succeed: in the 2026-11-28
     real-panel smoke (an APFS disk image) the first attempt ended `indeterminate` and
     left the folders behind, and every later attempt was refused. So the writer refuses a
     chosen folder that is a volume root (`URLResourceKey.isVolumeKey`) as
     `volumeRootDestination` before Foundation is asked, and the user is told to choose a
     folder on the drive. A volume root on the private root's device still stages under
     the private root. When the volume-root answer cannot be read, the checks after
     Foundation's answer decide, as before. Folders below a volume root are unaffected.
     Record: `docs/decisions/2026-11-29-export-refuses-volume-roots.md`.
   - **Owner decision 2026-09-30 (E2 review): containment.** In the sandbox, the
     item-replacement directory lives under `~/Library/Containers/<id>/Data`, so the rule
     above refused exports to the home-folder root (`~/x.html`). It is replaced by this rule.
     Staging is accepted only when either:
     - (a) the returned directory is not inside the chosen folder at all; or
     - (b) all of the following hold:
       - it lies strictly inside an injected app-private root (the sandbox container's data
         directory, supplied by App only when running sandboxed; otherwise there is none);
       - the chosen folder is a proper ancestor of that root;
       - it is neither the chosen folder nor a direct child of it.

     Everything else stays refused, including:
     - staging inside a chosen folder that is equal to or inside the app-private root (a
       chosen folder there is fine when the staging directory lies outside it, under rule (a));
     - a direct child of the chosen folder;
     - a directory inside the chosen folder but outside the root.

     The root must already exist before staging begins: it is proven to be a directory with no
     symlink anywhere (`AT_SYMLINK_NOFOLLOW_ANY`, final component included) before Foundation is
     asked for a directory, so Foundation's `create: true` cannot have created it. If it cannot be
     proven, only rule (a) applies.

     Spellings are compared canonically:
     - the staging directory and the root via `getattrlist(ATTR_CMN_FULLPATH)`;
     - the chosen folder as proven by the leaf proof;
     - component by component.

     The chosen folder therefore never gains a new visible entry: anything created lies below
     pre-existing `Library/Containers/…` directories.
2. **Staged bytes.** Create exactly one staged file there with `open(O_CREAT | O_EXCL |
   O_NOFOLLOW | O_WRONLY)`, write and `fsync` the complete artifact, and record its
   `st_dev`/`st_ino` identity.
3. **Leaf proof.** Inspect the exact panel URL path with
   `fstatat(AT_FDCWD, leaf, …, AT_SYMLINK_NOFOLLOW_ANY)`, so no path component may be a
   symlink; the parent path must be a directory.
   - absent → the new-leaf disposition;
   - a regular file whose identity equals the one the panel approved → the
     confirmed-overwrite disposition;
   - anything else fails closed:
     - a symlink, a directory, a device or FIFO;
     - a case or normalization alias of an existing entry;
     - an identity or type change since panel inspection.

   Repeat this proof immediately before publication.
4. **Publication by path.**
   - New leaf: `renameatx_np(AT_FDCWD, staged, AT_FDCWD, leaf, RENAME_EXCL |
     RENAME_NOFOLLOW_ANY)`.
   - Confirmed overwrite: the same call with `RENAME_SWAP | RENAME_NOFOLLOW_ANY`. This
     leaves the displaced original at the staged name inside the item-replacement directory.
   - Still forbidden: ordinary rename-overwrite, truncating direct write, and destructive
     fallback.
5. **Postflight.**
   - Inspecting without following links proves the leaf holds the staged identity. For a
     swap, it also proves the staged name holds the exact panel-approved displaced identity.
   - Only then unlink the displaced original and remove the item-replacement directory.
     Success requires proving both are absent.
   - If postflight finds a mismatch, a reverse swap is allowed only after an exact two-name
     proof.
   - Otherwise preserve both identities and report committed-but-indeterminate, with the
     exact leaf path and the exact item-replacement path.
   - When the item-replacement path holds the user's displaced original, the report must say
     so plainly. It is a hidden temporary location inside the app container, which the OS may
     purge (not verified), so the user should recover the file promptly. PR E2 must not claim
     that location is durable.
   - There is no automatic retry or cleanup.
6. **Accepted residual.**
   - The chosen parent is never held, so there is no parent-namespace stability proof. The
     window between the last inspection and `renameatx_np` is name-based. It is bounded by:
     - `RENAME_EXCL`, which never clobbers an entry that appears in that window;
     - `RENAME_NOFOLLOW_ANY`, which refuses a symlinked path component;
     - swap postflight, which detects an unexpected displaced identity.
   - The chosen parent cannot be `fsync`ed. After a crash, the rename's durability relies on
     the filesystem's metadata ordering rather than an explicit parent sync (the retired
     writer synced the parent).
   - Indeterminate residue lives in a temporary, possibly purgeable location (step 5).
   - These name-based operations are not described as identity-atomic.

The same mechanism serves every panel destination, including folders inside an open
workspace. The parent-anchored export path is therefore retired, not kept as a second mode.

This also applies to the App ownership inspection. Today it derives the destination's
identity, canonical spelling, and case sensitivity from parent descriptors:
`WorkspaceFileSystemLocation(fileURL:)`, `inspectFileTarget`, and `parentIsCaseSensitive`
all go through `withAnchoredParent`. Under a leaf-only grant it would therefore refuse
Desktop and Documents too. PR E2 must derive these from leaf-path metadata instead, while
keeping the same authoritative inventory and outcome types. Candidate sources, to be
proven in E2:
- `fstatat` identity;
- `fcntl(F_GETPATH)` on an opened existing leaf for canonical spelling;
- the parent URL's `volumeSupportsCaseSensitiveNames`.

Authority lifetime is unchanged:
- nothing is bookmarked or journaled;
- the item-replacement directory and the leaf authority are released when the operation
  ends.

**D5 amendment evidence (owner Mac, 2026-09-29, macOS 27.0 26A428, sandboxed Debug):**

| Run | Destination | Result |
|---|---|---|
| PR F Phase A (`phase3-export-html-command` 7edc45d, parent-anchored writer) | (a) folder inside the open workspace | Pass |
| | (b) `~/Desktop` | Refused at inspection: `ExportArtifactFailure.parentAuthorityUnavailable`; nothing written |
| | (c) `~/Documents` | Same as (b) |
| Staging probe (DEBUG-only, `phase3-export-staging-probe` bc6c097, not merged) M1 = the mechanism above | `~/Desktop`, new leaf | `RENAME_EXCL` = 0; leaf holds the staged identity; staged name absent; directory removed (`rmdir` = 0) |
| | `~/Documents`, new leaf | Same |
| | `~/Desktop`, panel-confirmed overwrite | `RENAME_SWAP` = 0; leaf holds the staged identity; staged name holds the original inode; displaced original unlinked; directory removed (`rmdir` = 0) |
| | iCloud Drive (`~/Library/Mobile Documents/com~apple~CloudDocs`, `isUbiquitousItem(parent) = true`) | Same as the new-leaf rows, uncoordinated |
| | The PR F (a) folder, `~/plainsong-export-smoke/exports` (control) | Same |

In every probe run:
- the item-replacement directory was inside the app container, on the same `st_dev` as
  the destination;
- `lstat` of the parent path succeeded;
- `lstat` of the leaf returned the file, or `ENOENT` for a new leaf, and never `EPERM`.

The probe's M2 comparison (`FileManager.replaceItemAt`) also passed everywhere. The probe
did not exercise the ownership inspection. External volumes were not tested.

**Owner decisions (2026-09-29):**
- **Q1 — iCloud: coordinate.** When the destination is ubiquitous, PR E2 wraps
  publication in `NSFileCoordinator.coordinate(writingItemAt: leaf, options: .forReplacing)`.
  The probe succeeded uncoordinated, but Apple documents coordinated writes for ubiquitous
  items. Coordination is an addition; it grants no sandbox authority.
- **Q2 — external volumes: accepted as untested.** PR E2 fails closed on cross-device
  staging and on missing exclusive/swap-rename support. PR F's owner smoke case (e) records
  real external-volume evidence.
- **Q3 — file mode: decided.** The retired writer created `0600`, like Save Copy; the
  probe used `0644`. PR E2 does this:
  - a new leaf gets the process umask default (`0666 & ~umask`, normally `0644`), matching
    other macOS apps' saved files;
  - a confirmed overwrite keeps the displaced file's permission bits, as `NSDocument` does.

  A `0600` HTML file uploaded with permission-preserving tools (`rsync -a`, `scp -p`) is
  unreadable by a web server.

The exception is narrow. The export path must still refuse to:

1. Write in any of these cases:
   - without a fresh successful panel result;
   - after cancellation;
   - when the exact panel leaf or a same-device item-replacement directory cannot be
     established (amended 2026-09-29);
   - by falling back to a direct write or another directory.
2. Follow a symlink or replace a directory, device, or other non-regular destination. A
   new leaf must use exclusive publication; a confirmed overwrite may swap only with the
   exact regular-file identity approved by the panel. Every observed identity/type change
   before publish fails closed, and every unexpected post-swap identity is preserved.
3. Overwrite any identity returned by the existing authoritative App ownership inventory
   used by Save Copy and workspace mutations—not a new export-specific URL list. That
   inventory includes current, warm/cached, retired, quarantined/detached, editor-bound,
   context-only, recovery, and indeterminate aliases. Comparison includes hard links and
   the filesystem's case/canonical aliases, not only URL-string equality.
4. Intentionally create a delivered sibling asset/font file, intermediate directory,
   persistent recovery journal, or second export output. The writer's own temporary entries
   are the operation-private item-replacement directory and its single staged file
   (amended 2026-09-29; shared-ancestor reporting clarified 2026-10-01):
   - These are the only operation-owned temporary entries. If Foundation places that directory
     in the chosen folder
     (its fallback creates it before any check can run), fail closed. Remove the directory
     only if it is empty and its identity matches; otherwise report its exact path. The one
     exception is a directory below the app-private root under step 1's owner decision of
     2026-09-30: it adds no entry to the chosen folder itself.
   - Foundation can also create shared ancestors such as `.TemporaryItems/folders.<uid>`
     before containment runs. Their tracked namespace uncertainty is reported by exact
     `unprovenDirectoryURLs` under E6; those ancestors are never deleted or assumed to be
     operation-owned. A universal no-extra-entry observation remains an owner sandbox smoke.
   - Neither operation-owned entry may survive a reported success.
   - Either operation-owned entry may remain only after a truthfully reported indeterminate
     failure, at an exact reported path, so that no identity is destroyed.
5. Rekey a session, mark source saved/clean, change recents, adopt the export as the
   current document, or enter the workspace mutation/recovery journal.
6. Retry silently at an old/stale URL or treat a partial/uncertain write as success.

**Rejected:**
- **The retained workspace mutation API.** Routing exports through it would misclassify a
  derived one-shot artifact as canonical workspace state, and would retain authority the
  user did not ask Plainsong to keep.
- **A broad, uncoordinated URL write.** The one-shot path stays exact-leaf, fail-closed,
  and side-effect-free on the document.

Also rejected by the 2026-09-29 amendment:
- **Keeping parent-anchored sibling staging.** The owner smoke shows a leaf grant cannot
  open the parent.
- **Asking the user to grant the containing folder**, for example with a second open
  panel. That is non-standard export UX and wider authority than one artifact needs.
- **Writing or truncating directly into the leaf.** A failure leaves a partial file, and an
  overwrite destroys the original before the new bytes are proven.
- **`FileManager.replaceItemAt` as the production primitive.** It passed the probe, but its
  internal backup and cleanup cannot provide D5's exact displaced-identity proof or its
  indeterminate-path reporting.
- **`NSFileCoordinator` as the authority mechanism.** Coordination grants no sandbox
  authority. It is considered only as an additional wrapper for ubiquitous destinations
  (Q1).

**Owner sign-off:** Required because this is an explicit, narrowly bounded exception to
the repository's strongest filesystem-authority policy. The 2026-09-29 mechanism amendment
needs owner approval of its docs PR. Q1–Q3 were answered 2026-09-29.

## 4. Layering

```text
App
  File commands, exact document snapshot, NSSavePanel / NSPrintOperation orchestration,
  one-shot write result and user-visible errors
    PreviewKit                          WorkspaceKit
      offscreen PreviewController         one-shot non-retained artifact writer:
      lifecycle, render/result fencing,   item-replacement staging + exact-leaf
      asset:// policy, WKWebView          RENAME_EXCL / RENAME_SWAP publication with
      PDF and print APIs                  no-follow fstatat proofs (D5, amended 2026-09-29)
        preview-src
          completed render, protocol-v6 static HTML serializer, asset/style finalization
```

- App composes the operation; it does not construct HTML or read live DOM.
- PreviewKit owns WebKit and the custom asset scheme. It does not import App or
  WorkspaceKit.
- PR E's one-shot artifact writer lives in **WorkspaceKit**, beside — not inside — the
  retained mutation path. It exposes a one-shot API that consumes the panel-granted URL
  for exactly one operation, holds no bookmark, journal, session, or recovery authority,
  and returns a typed committed / not-committed / indeterminate outcome. App calls it
  directly; PreviewKit never does, and this adds no PreviewKit → WorkspaceKit edge.
- **Rejected:** implementing D5's publication primitives in App or PreviewKit.
  WorkspaceKit already owns the only audited `renameatx_np` and identity-proof
  implementations. A second copy is exactly the drift that forced
  `WorkspaceRootContainment` to be extracted in the first place. The amended D5 leaf-path
  publication stays in WorkspaceKit beside those primitives.
- `preview-src` owns static DOM serialization and never gains filesystem authority.
- MarkdownCore remains canonical source/model only. Export v1 needs no new parser.
- The one-shot write is not a WorkspaceKit Save/Save Copy operation and does not weaken
  those retained-authority contracts.
- No new Swift or npm dependency is allowed. Any bridge change obeys `project-reference.md` §17.5.

## 5. Product Contract (v1)

### 5.1 In scope

| Surface | Contract |
|---|---|
| Export unit | The entire current document from one exact source/file-kind/asset-root/theme snapshot. No selection-only or workspace-batch export. |
| HTML | One static, self-contained `.html` file using D3. No script or live Plainsong bridge. |
| PDF | One `.pdf` file produced silently through D4 after a one-shot save-panel selection. |
| Print | Standard macOS print panel from the same completed offscreen render. |
| Markdown body | The sanitized preview result, including GFM, math, highlighted fences, task-checkbox appearance, and rendered Mermaid. |
| Frontmatter | **Excluded**, matching the current preview body. v1 does not add a frontmatter table/block to exports. |
| MDX | Export the current non-executing preview placeholders: ESM chip rows, JSX component cards, and expression code chips. Never compile or execute user components. |
| MDX/render error | Fail the export with an actionable error. Never export a blank page, the previous document's DOM, or a stale last-good MDX render. |
| Images/styles | D3 exactly for HTML, PDF, and Print. Rejected/over-budget images become inert placeholders; built-in styling/fonts needed for static fidelity are embedded. |
| Theme | Respect the current built-in preview theme at invocation. Resolve `system` to the current light/dark appearance and freeze it in HTML/PDF/Print. |
| Layout modes | Source-only, source+preview, and Experimental WYSIWYG export content-equivalent HTML for the same snapshot and deterministic resources; generated renderer IDs need not be byte-identical. No path may depend on visible-preview layout. |
| Source/session effects | None: no text, selection, scroll, dirty/baseline, identity, recents, workspace tree, or recovery-state mutation. |

### 5.2 Deferred

- Selection-only, multi-document, and whole-workspace export.
- Page headers/footers, custom paper presets, and PDF post-processing.
- Editable/live HTML, embedded Plainsong runtime, or checkbox writeback.
- Any alternative asset packaging mode.

### 5.3 Hard constraints

1. The source, file kind, base directory/root, and resolved theme form one immutable
   operation snapshot. A newer export cancels or supersedes older work; stale results
   cannot write.
2. Only the dedicated offscreen controller may supply output. Visible preview scroll,
   theme, geometry, and DOM are read-only and must remain untouched.
3. `renderComplete` plus D2's correlated `ready(html)` barrier is required. A render/MDX
   failure, stale `renderID`, incomplete resource finalization, PDF failure, or write
   uncertainty is an export failure. Never substitute stale DOM or a partial artifact.
4. The dedicated controller forces remote images off before its first render. No
   HTML/PDF/Print operation performs a remote network fetch or retains an `asset://`,
   `file:`, remote, or workspace-path image source.
5. D3's per-image, aggregate decoded, and final serialized-size limits plus its CSP and
   URL-sink allowlist apply before HTML/PDF/Print success.
6. HTML/PDF uses only the current one-shot panel URL and D5's refusal rules.
7. Protocol v6, mirrored Swift/TypeScript changes, and the regenerated bundle land in
   one commit.
8. Export adds no dependency and never enters the editor typing path.

## 6. Architecture Sketch

Names below are non-binding; capabilities and boundaries are binding.

### 6.1 App operation snapshot

App captures a sendable export request containing exact source text, file kind, source
identity/revision, workspace asset root/base directory, resolved preview theme, output
kind, and a monotonic operation ID. Panel presentation and output writing remain
main-actor orchestrated, while stale/cancel checks fence every suspension.

### 6.2 Offscreen render lifecycle

PreviewKit constructs a fresh controller at export start, installs the snapshot's asset
root/theme, forces remote images disabled before bridge readiness or rendering, submits
one render, and waits for the exact `renderComplete`. The operation owns and releases
this controller. There is no shared visible-WebView fallback.

### 6.3 Static HTML serializer

After exact render completion, Swift begins the protocol-v6 `exportHTML` discovery
round. `preview-src` lists required resources; PreviewKit resolves images and bundled
fonts; Swift returns typed data/omission outcomes in the finalization round.
`preview-src` applies them to the dedicated live DOM and to a static clone, waits for
fonts/images, removes runtime behavior from the clone, enforces D3 bounds/CSP/URL sinks,
and replies with `exportHTMLResult.ready(html)` or failure. Tests parse the returned HTML
and prove it is self-contained and offline. HTML, PDF, and Print all require this one
barrier.

### 6.4 PDF / Print and destination commit

PreviewKit supplies either PDF bytes from `createPDF`/`pdf(configuration:)` with an
explicit rect — one continuous full-content page, or D4's fixed-height pagination if E0
records that the continuous page is unreachable — or a paper-paginated `NSPrintOperation`
from `printOperation(with:)`. App writes HTML/PDF only after the
appropriate save panel returns an exact URL and D5 validation succeeds. Cancellation
destroys the offscreen controller and writes nothing.

## 7. Review-Sized PR Split

One review-sized PR at a time, each branched from then-current `origin/main` and opened
against `main`. Maintainer squash-merges; never push to `main`, force-push, or merge your
own PR.

| PR | Scope | Gates |
|---|---|---|
| **A — spec (this PR)** | `docs/export-gates.md`, one Decision Log row, and the new export-specific R19 row in `docs/risk-register.md` only. No behavior, dependency, menu, bridge, test, or gate-status change. | Closes none |
| **B — mechanism spike** | E0 only: dedicated offscreen controller, exact `renderComplete`, diagnostic nonempty PDF bytes, and visible-scroll non-interference in a production-shaped hosted spike. This is D1's narrow pre-v6 feasibility exception: no File menu, destination write, or production export API. Remove or keep spike code only if its test seam is production-safe. | E0 only |
| **C — bridge + static semantics** | Protocol v6 request/result and shared export-ready barrier, mirrored Swift/TS types, regenerated bundle, successful/stale/error fencing, static document skeleton, frontmatter/MDX/theme/runtime-removal snapshots. No asset inlining, App command, or destination write. | Partial E1–E3 |
| **D — assets + offline fidelity** | PreviewKit resource resolution, deterministic allow/omit outcomes, per-image + aggregate caps, CSS/font embedding, CSP/URL-sink enforcement, finalized live export DOM, and offline hosted reopen. No App File command or destination write. | Closes E2–E3; partial E1/E4 |
| **E — one-shot artifact writer** | Headless exact-URL grant/descriptor service, exclusive new-leaf publication, non-destructive confirmed-overwrite exchange/postflight, authoritative ownership-inventory collision checks, refusal matrix, and fault-injection tests. No menu, panel presentation, render, or document-state mutation. | Partial E6/E9 |
| **E2 — leaf-path writer (D5 amendment, 2026-09-29)** | Replace PR E's parent-anchored publication with amended D5: same-device item-replacement staging, exact-leaf no-follow `fstatat` proofs, and `RENAME_EXCL` / `RENAME_SWAP` by path with `RENAME_NOFOLLOW_ANY`. Also: the postflight, reverse-swap, and indeterminate reporting that includes the item-replacement path; fail-closed cross-device or unsupported-volume handling; Q1–Q3 decisions; and fault-injection tests. Rework the ownership inspection so that identity, canonical leaf name, and case sensitivity come from leaf-path metadata; keep the authoritative inventory and the typed outcome. No menu or render change. | Re-proves the reopened E6 bullets, including ownership; the sibling bullet |
| **F — App HTML export** | Export as HTML… File command, immutable operation snapshot, `NSSavePanel` orchestration through PR E2's writer, cancellation/errors/accessibility, and standalone HTML acceptance. | Closes E1; HTML portions of E4/E6–E9 |
| **G — PDF / Print acceptance** | Export as PDF… via `createPDF`; Print… via `printOperation`; full-content/paper-page acceptance, PDF one-shot write through PR E2's writer, all-command hosted matrix, performance/security regression, final owner evidence. | Closes E4–E9 remaining work |

D3–D5 owner sign-off was recorded 2026-08-13 (after E0, before PR C). If a later
implementation needs a different fixed choice, update this spec and the Decision Log in
a separate reviewed docs PR before changing production behavior.

## 8. Gates

Checkboxes start unchecked. Evidence lines are filled only when the gate closes.

### E0 — Offscreen render + PDF bytes (blocking mechanism spike)

- [x] A dedicated offscreen `PreviewController` becomes ready, renders a named
  Markdown/MDX fixture, and receives `renderComplete` for the exact submitted
  `renderID`.
- [x] The controller receives a nonzero export viewport, and its explicit
  `WKPDFConfiguration.rect` equals the measured full scrollable content bounds.
- [x] A multi-viewport fixture produces nonempty PDF data with a valid `%PDF-` header;
  parsed/extracted output contains distinct first- and last-block sentinels in order, so
  a blank or first-viewport-only PDF cannot pass.
- [x] A fixture whose laid-out content height **exceeds 14,400 pt** (PDF's default
  single-page maximum, per D4) is measured separately, and the observed behavior at and
  beyond that bound is recorded: continuous capture, clipping, scaling, an API failure,
  or an invalid page box. A few-viewport fixture sits far below this bound and cannot
  stand in for it — without this bullet E0 can pass while the continuous-page model is
  already broken for ordinary long-form posts.
- [x] If the continuous page is unreachable past that bound, D4's fixed-height pagination
  fallback is exercised on the same fixture and proves no content is duplicated or
  dropped across page breaks. Record GO for continuous, GO for paginated, or NO-GO.
- [x] The same spike begins while a visible preview is scrolled away from the top and
  proves its scroll position, theme, DOM/render ID, and first responder are unchanged.
- [x] Source-only and Experimental WYSIWYG both succeed without mounting a visible
  preview.
- [x] Failure/timeout/cancellation produces no visible-WebView fallback and no output.
- [x] The PDF-byte call remains diagnostic-only: it has no App/product entry point,
  destination write, or claim that resource readiness is solved before protocol v6.
- Evidence: **GO (paginated)** —
  `testDedicatedOffscreenControllerRendersNamedMarkdownAndMDXAtExactSubmittedRenderIDs`,
  `testExplicitFullContentRectAndNegativeViewportControlProveMultiViewportPDF`,
  `testTallCaptureEnumeratesBoundOutcomeAndPaginatesWithoutDuplicateOrDroppedSentinels`,
  `testVisiblePreviewStateAndFirstResponderRemainUnchangedDuringOffscreenCapture`,
  `testSourceOnlyAndExperimentalWYSIWYGExportWithoutMountingVisiblePreview`,
  `testRenderCompleteAloneIsInsufficientAndFailureTimeoutCancellationReleaseResources`,
  and `testDiagnosticPDFCallStaysTestOnlyInMemoryWithProtocolV5AndNoDestinationWrite`.
  The hosted tall fixture measured **28,816 pt**. Full-rect capture clipped into page
  boxes of **14,400 + 14,400 + 16 pt**; a block-boundary-aware fixed-height plan at
  **14,400 pt** produced three pages with all **420** sentinels exactly once and in
  order. The multi-viewport negative control measured **11,533 pt** against a **600 pt**
  viewport and omitted the last sentinel as required.

### E1 — Immutable snapshot and lifecycle fencing

- [x] One operation captures exact source, file kind, source identity/revision,
  base-directory/root, resolved theme, and monotonic operation ID.
- [x] A newer export, document switch/edit, workspace switch/close, or task cancellation
  prevents an older result from reaching a destination write.
- [x] Render or MDX error fails explicitly; no blank, prior-document, or stale
  last-good DOM is returned.
- [x] Offscreen controller/task/resources are released on success, failure, and cancel.
- PR C evidence: `ExportHTMLLifecycleTests` covers cancellation (including pre-cancel),
  timeout (production default 15 seconds), explicit `invalidate()`, the WebContent
  termination delegate callback, bridge-send failure, supersession, and shared render
  readiness. The four terminal lifecycle cases assert pending-continuation removal and
  weak controller/WebView release after owner invalidation. This injects the termination
  notification; it does not kill an OS WebKit helper. `ExportHTMLHostedTests` rejects
  MDX stale/error output. PR D adds `testResourceResolutionTaskIsCancelledWhenExportFinishes`,
  which cancels the off-main resource-read task when the export finishes. App snapshot and
  destination-write fencing remained PR F at that stage; the Phase B evidence below closes them.

- PR F Phase B evidence: `ExportHTMLCommandAppTests` closes snapshot/lifecycle
  integration with `testSnapshotCapturesExactSourceRevisionAssetsThemeAndMonotonicIdentity`,
  `testDocumentEditWhileThePanelIsOpenPreventsTheWrite`,
  `testSupersedingExportPreventsTheOlderWrite`,
  `testDocumentSwitchAndCloseFenceBothPanelAndPreparedArtifact`,
  `testWorkspaceCloseAndEditFenceThePreparedArtifact`,
  `testSwitchAwayAndBackStillFencesTheExport`,
  `testClosingTheOriginWindowFencesThePreparedArtifact`,
  `testPanelCancelAndProgressCancelAreSilentAndReleaseTheController`, and
  `testWeakControllerAndWebViewAreReleasedAfterSuccessFailureAndCancel`.
  `testMDXSyntaxErrorFailsWithoutWriting` plus PreviewKit's
  `testMDXSyntaxErrorFailsInsteadOfExportingLastGoodDOM` close the error bullet.
  Title/default-name parsing is off-main against captured source; every await is fenced,
  and only the final synchronous `writeExportArtifact` call may publish.

### E2 — Export contract introduced in protocol v6

- [x] Swift and TypeScript list the same 10 ordered message names, including correlated
  `exportHTML` / `exportHTMLResult`, with matching protocol versions.
- [x] Discovery/finalization rounds, request/result IDs, and completed `renderID` are
  validated; stale, duplicate, out-of-order, malformed, and failure results cannot
  succeed.
- [x] `ready(html)` is impossible for current MDX error/stale-last-good DOM, before
  resource outcomes apply, before `document.fonts.ready`, or while a retained image is
  undecoded.
- [x] `make preview-bundle` output and Swift/TypeScript protocol tests land in the same
  commit as the bridge change.
- [x] No production path evaluates `document.documentElement.outerHTML` outside the
  typed protocol.
- Ordered-name/version evidence: `preview-src/test/protocol.test.ts` and
  `PreviewKitTests.testBridgeProtocolVersionAndMessageOrder` pin the ten ordered names
  and the shared protocol version. PR D bumped 7 → 8 because a repeated image's
  outcome now names the first outcome through `dataURIFrom` instead of repeating its
  data URI (`ExportHTMLProtocolTests.testRepeatedEmbedOutcomeReferencesTheFirstDataURIRoundTrip`;
  JavaScript rejects forward, dangling, chained, or doubly specified references in
  `export-html-hardening.test.ts`). The line-break option in v9 kept the same message names.
  `ExportHTMLProtocolTests` covers the mirrored title payload;
  `ExportHTMLBridgeDecodingTests` checks direct dictionary decoding against Codable,
  malformed rejection, and a multi-MB receipt. Early ready, duplicate discovery,
  and superseded results stay fenced; duplicate discovered resource IDs fail before
  resolution (`ExportHTMLLifecycleTests.testDuplicateDiscoveredResourceIDsFailBeforeResolution`),
  and finalization fails with `resources-changed` if the image DOM no longer matches
  discovery (`export-html-hardening.test.ts`). PR D readiness evidence is
  `export-html.test.ts` (finalization-before-ready and MDX stale/error),
  `export-html-review.test.ts` (fonts and style collection must settle), and
  `export-html-assets.test.ts` (`does not emit ready before image decode resolves`).
  An image WebKit cannot decode becomes its placeholder and export continues; `ready`
  still requires every retained image to be a decoded candidate
  (`export-html-hardening.test.ts`, finding 4 cases). That proof decodes each distinct
  data URI once in the export WebContent process. The finalized live-DOM `<img>` nodes
  are inserted synchronously right before `ready` and are not decoded in place, so
  **PR G must await `decode()` on those live nodes before PDF or Print capture** (D2
  barrier item 3).
  The static document is built by `buildStaticExportHTML`; production export does not
  read `document.documentElement.outerHTML`. The regenerated preview bundle is in this
  commit. E2 is closed.

### E3 — Static HTML and product semantics

- [x] Output is a parseable complete document (`doctype`, `html`, `head`, `body`) with
  no bridge/runtime script, event handler, or checkbox writeback.
- [x] Output carries D3's exact CSP; every HTML/SVG URL-bearing attribute and CSS
  `url(...)` is accepted only by the documented scheme/fragment/data allowlist.
- [x] Markdown kitchen-sink output preserves GFM, math, highlighted code, task-checkbox
  appearance, and Mermaid output.
- [x] Frontmatter is absent from the body; `<title>` follows D3's frontmatter / first
  document heading / `Untitled` rule.
- [x] MDX fixture exports ESM/JSX/expression placeholders without component execution;
  syntax-error/stale-render export fails.
- [x] `system`, light, and dark themes freeze the correct resolved built-in styling.
- PR C evidence: `ExportHTMLTitleTests` and `export-html-review.test.ts` cover title
  precedence, a non-leading H2, MDX component-card headings before the document heading,
  CSS closing-tag injection, exception-to-failure results, inline raster preservation,
  shared image MIME policy, and superseded discovery without export resource attributes.
  Only a successful finalization writes the finalized static nodes into the dedicated
  offscreen export DOM, synchronously before `ready`; failed or superseded exports leave
  it untouched (`export-html-hardening.test.ts`, finding 8 case).
  `ExportHTMLHostedTests.testSuccessfulMarkdownExportIsAStaticDocument` requires
  `--preview-bg`, defined in the bundled CSS, instead of accepting the root element.
  WebKit refuses CSSOM reads of linked file-origin stylesheets; `build.mjs` supplies
  the exact same CSS input as `bundle.css`, while readable renderer-injected styles
  still come from CSSOM. No export-time fetch occurs. Inline raster preservation here
  now goes through Swift normalization. PR D evidence: `export-html-assets.test.ts`
  pins the exact CSP and URL/SVG sinks. The review fixes replace the CSS `url()` regular
  expression with a CSS-syntax scanner: `export-html-hardening.test.ts` drops `@import`
  (including escaped `@\69mport`), neutralizes `image-set()`, escaped `u\72l(`, and
  url values containing `)` or quotes, fails closed on unterminated url(), and sanitizes
  generated-SVG `style` and presentation attributes. `<` is escaped before the scan, so
  nothing transforms the scanner's output: escaping afterwards had turned `\<url(` into
  `\\3c url(`, a live url() token. `export-css-urls.test.ts` covers that vector in head
  CSS, an SVG `<style>`, and a `style` attribute, and re-scans the sanitized output of
  25,745 generated escape, comment, backslash-newline, custom-property, and `var()`
  inputs to find only `url()`, fragments, or manifest fonts. A malformed url() keeps the
  enclosing `}` so later rules survive.
  `ExportHTMLOfflineTests.testEscapedLessThanURLSinksStayNeutralInTheReopenedDocument`
  reopens the export in WebKit and checks its CSSOM and computed styles: with the
  previous sanitizer, `list-style-image` resolved to the remote URL.
  `ExportHTMLHostedTests` covers the static
  document, disabled checkboxes, MDX placeholders, and MDX failure;
  `export-html.test.ts` freezes dark styling; `ExportHTMLOfflineTests` resolves `system`
  to light or dark.
  Kitchen-sink evidence (2026-11-17):
  `ExportHTMLKitchenSinkAppTests.testKitchenSinkMarkdownExportKeepsGFMMathCodeTasksAndMermaid`
  exports the real `Fixtures/kitchen-sink.md` through the product command under light and
  dark, then reopens the written file in a fresh non-persistent WebKit view. The reopened
  document renders the table with its right-aligned column, strikethrough, and the bare
  URL and email autolinks. Its five task checkboxes are laid out, two checked, none
  writable. KaTeX typesets the inline formula and both display blocks. All nine
  non-Mermaid fences keep their language class and token spans, and the computed keyword
  color is each theme's `--hl-keyword`. Both Mermaid diagrams are SVG with their own
  labels, and no Mermaid fence stays raw. The title is "Kitchen Sink Fixture" and no
  frontmatter value is in the body; the fixture's first heading has the same text, so this
  does not show frontmatter precedence, which `ExportHTMLTitleTests` covers. The export
  reports exactly one omitted image, the fixture's missing `./assets/example-image.png`.

### E4 — Assets, fonts, and offline fidelity

- [x] Contained PNG/JPEG/GIF/WebP at exactly the existing ≤ 10 MiB boundary become
  MIME-correct data URIs; cap+1 is rejected.
- [x] Distinct decoded raster bytes stop at exactly 32 MiB and final HTML UTF-8 stops at
  exactly 64 MiB. Repeated-reference fixtures prove decoded bytes count once but each
  serialized occurrence counts; first-over-limit images become deterministic
  placeholders in stable document order.
- [x] Traversal, symlink escape, SVG, unsupported, missing/unreadable, malformed/oversize
  authored `data:`, and remote-image fixtures become deterministic inert alt
  placeholders with no original `src`.
- [x] Exported HTML contains no `asset://`, `file:`, workspace path, remote image URL, or
  sibling resource dependency and renders with networking disabled.
- [x] KaTeX CSS/fonts and generated KaTeX SVG, highlight.js markup/theme CSS, and
  generated Mermaid SVG/theme survive reopening the standalone file; user-authored SVG
  remains rejected.
- [x] CSS URL and SVG-href malicious fixtures prove only manifest-known font data and
  same-document generated fragments survive; no external URL sink remains.
- [x] Resource finalization is complete before HTML/PDF/Print success is reported.
- [x] HTML: a network interceptor proves zero HTTP(S) requests across initial render,
  discovery, finalization, serialization, and standalone reopen, even with the live
  remote-image preference enabled.
- [x] PDF capture and Print preparation issue zero HTTP(S) requests under an interceptor.
- Evidence: `ExportResourceResolverTests` (10 MiB PNG boundary, JPEG/GIF/WebP MIME,
  32 MiB distinct bytes, repeated references, traversal/symlink/SVG/remote/data-URI
  rejection, manifest woff2), `ExportResourceResolverReviewTests` (100 references to one
  image carry its data URI once across the bridge; header-only and corrupt PNG/JPEG
  that still type-sniff are omitted because acceptance now requires an ImageIO decode;
  repeated authored `data:` images are answered before any decode),
  `export-html-assets.test.ts` (exact 64 MiB HTML, per-image serialized cap measured
  on the sanitized document, URL sinks, user SVG removal), `export-css-urls.test.ts`
  and `ExportHTMLOfflineTests.testEscapedLessThanURLSinksStayNeutralInTheReopenedDocument`
  (CSS URL sinks, including the escaped-`<` vector, stay neutral in WebKit),
  `export-html-hardening.test.ts`
  (an image without a validated outcome fails closed to its placeholder, font IDs never
  collide, and the budget agrees with the final length check), and
  `ExportHTMLOfflineTests.testOfflineReopenRendersEmbeddedResourcesWithoutNetwork`
  (custom-scheme reopen; image, KaTeX, highlight, and Mermaid render; one document
  request).
  `ExportPDFOfflineTests.testPDFCaptureIssuesZeroHTTPRequestsWithLiveRemotePreferenceOn`
  repeats that pre-construction proxy for the PDF command and for Print preparation,
  then proves the positive control still records the `.invalid` host request.

- PR F HTML interceptor evidence:
  `ExportNetworkInterceptorTests.testExportIssuesNoHTTPRequestsEvenWhenTheLivePreviewAllowsRemoteImages`
  (Markdown and MDX) and the sandboxed App's
  `ExportHTMLOfflineTests.testProductCommandAndWrittenHTMLIssueZeroHTTPRequestsWithLiveRemotePreferenceOn`.
  Both refuse loopback proxy tunnels and then prove the live-preview positive control
  reaches that recorder. The App test installs its proxy data store before constructing
  the export controller; its unblocked positive control uses the same pre-construction
  data-store setup and must record the `.invalid` host request. The App test reopens the actual written file without the
  export content blocker and verifies embedded image, math, code, and Mermaid.
  `PreviewController.makeHTMLExportController` installs its HTTP(S) content rule before
  the bundled page loads: detached images can initiate a load before JS rewrites them.

### E5 — Separate PDF and Print mechanisms

- [x] Export as PDF… uses `createPDF` / the async `pdf(configuration:)` overlay and
  an explicit rect, writes nonempty valid PDF bytes without opening the print panel, and
  preserves first/last sentinels in order. The page model asserted here is whichever one
  E0 recorded — one continuous full-content page, or D4's paginated plan (now the A1
  variable-height plan) with no content duplicated or dropped across breaks. It is not
  asserted as continuous independently of E0's result.
- [x] Print… prints the captured PDF through `PDFDocument.printOperation(for:
  scalingMode:autoRotate:)` (B1) and presents the standard macOS print panel; it does
  not show `NSSavePanel` first. The hosted tests assert `showsPrintPanel`,
  `showsProgressPanel`, and that the save-panel seam is not called; opt-in
  (`TEST_RUNNER_PLAINSONG_REAL_PRINT=1`, skipped by default) real `runModal` runs
  confirm a suppressed-panel job produces a readable PDF and that real-sheet
  cancel/supersede unwind the operation.
- [x] Both use the same completed offscreen snapshot and include finalized images,
  KaTeX, highlighting, Mermaid, MDX placeholders, and the right theme for the
  product (PDF: resolved invocation theme; Print: light by B1).
- [x] Print uses panel-controlled paper pagination; PDF/Print prove equivalent
  content/assets without asserting identical page breaks or theme — Print is
  deliberately light-only (B1: paper is white) while PDF keeps the resolved
  invocation theme.
- [x] Cancel/error paths close their panel/operation cleanly, write nothing, and do not
  touch the visible preview or source session.
- Evidence: `ExportPDFCommandAppTests.testExportPDFWritesAValidFileAndPrintWritesNothing`,
  `testPDFCancelAndPrintCancelWriteNothing`, `testThemesAndLayoutsProduceTheSamePDFText`,
  `testPDFCaptureErrorAndMidCaptureCancelWriteNothingAndStaySilent`,
  `ExportPDFLayoutAppTests.testProductionTallCaptureKeepsEverySentinelOnceInOrder`,
  `testPrintAspectBoundsPageHeightForThePaper`,
  `testWideTableCodeMathAndMermaidStayInsideTheCapture`,
  `testCaptureErrorAndMidCaptureCancelPropagateTyped`,
  `ExportPrintPaginationAppTests.testTallImageExtendsItsPrintPageWithoutFailing`,
  `testPhoneScreenshotPrintsOnceWithoutFailing`,
  `testTallMermaidFlowchartPrintsEveryNodeOnce`,
  `testWideTableWidensOnlyItsPrintPages`,
  `testLandscapePrintInfoProducesLandscapeShapedPages`,
  `testPrintPanelChoicesPersistOnlyWhenTheRunCompletes`,
  `ExportPrintSheetAppTests.testPrintCompletionResolvesExactlyOnceAndIsRetainedUntilDidRun`,
  plus the opt-in real-panel extras (`TEST_RUNNER_PLAINSONG_REAL_PRINT=1`, skipped by
  default): `testRealPrintJobProducesLightThemePDFWithEverySentinelOnce`,
  `testCancelDuringRealPrintSheetIsSilent`, and
  `testSupersedeDuringRealPrintSheetFinishesAndReleasesObjects`,
  `ExportPDFMatrixAppTests.testPDFAndPrintMatrixAcrossThemesAndFixtures` (the
  `printDocumentObserver` seam asserts each fixture's real content on the captured
  `PDFDocument` handed to PDFKit), and
  `ExportHTMLCommandAppTests.testPDFAndPrintLeaveEditorPreviewAndDocumentStateUnchanged`.
  With content asserted on the captured print PDF, only the final PDFKit-to-device
  print hop remains owner smoke, in `docs/export-pdf-print-checklist.md`.
  KaTeX, code, Mermaid, MDX placeholders, a wide table, and the light print theme are in
  the hosted capture/print job.
  Image and highlight evidence (2026-11-17):
  `ExportPDFContentAppTests.testPDFAndPrintPaintTheFinalizedImageAndHighlightedCode`
  runs Export as PDF… under light and dark and Print… under a dark preference, each a
  separate export of the same source. After each capture, the captured offscreen DOM
  holds the image as a loaded 96×48 `data:` image and the Swift fence's keyword spans, so
  both products read the same finalized offscreen pipeline. The light PDF, the dark PDF
  and Print captured the same text, and Print rendered light. In every resulting PDF the pages,
  rendered at 2×, paint the image's teal. The keyword `struct` has colored pixels;
  a prose control word has none. `testMissingImagePaintsNoSwatch` removes the image and
  finds no teal pixels in a light PDF, so in light the count comes from the image and not
  from theme or code colors. The control does not run in dark.

### E6 — One-shot sandbox write and refusal matrix

- [x] HTML/PDF writes use only the exact URL freshly returned by that operation's
  `NSSavePanel`; cancel, denied scope, and stale URL write nothing.
  Checked 2026-11-28 on the owner's decision. In the first real-panel run, all 17 exports
  wrote to the URL returned by that operation's panel, including the PDF whose folder was
  selected by mistake. Cancelling either save panel left the destination unchanged.
  `Scripts/check-export-sandbox-root.sh` covers denied publication. Its signed sandbox
  helper invokes the shared writer for a new HTML file in the home folder without a
  Powerbox grant. It checks for `.notCommitted(.publicationNotPermitted(code: EPERM))`
  and verifies that the destination, staged file and operation-private directory are absent.
  On 2026-11-30, running the script after `make generate` passed all 69 writer tests
  and the helper observed one denied publication attempt.

`testEveryInvocationRequiresAFreshPanelResultAndNeverReusesACancelledDestination`
and `testPanelCancelAndProgressCancelAreSilentAndReleaseTheController` cover fresh requests
and cancellation. `testDestinationIdentityCapturedAtPanelReturnCannotReplaceARacedLeaf`
checks that a file replaced after panel return keeps the other writer's content. The E1
stale-operation tests cover changes to the originating document.

The leaf-grant box below stays open. Of the eight real-panel
cases in `docs/export-html-phase-b-checklist.md`, four were checked on 2026-11-28
(Desktop and Documents, home-folder root, `café`, modes).
PDF seam (not Powerbox evidence): `testPDFExtensionRefusalAndFreshURLWriteNothingElse`
and `testPDFPanelDefaultsUseTheSanitizedTitleAndAFreshPanel`. Writer extension refusal
for `.pdf` remains `testExtensionMatchIsASCIICaseInsensitiveAndKindSpecific`.

Real-panel smoke (2026-11-28). Claude Code ran it through computer use at the owner's
request, and the owner chose which boxes it closes. Build: `main` at `15ec386f`, Debug,
sandboxed, re-signed ad hoc as `app.plainsong.exportsmoke` so the owner's own app stayed
untouched; macOS 27.0 (26A428). Source: `smoke.md` in a workspace, with frontmatter
`title: "Smoke: export/test"`, changed on disk between exports so that every overwrite
carries new content.

| Destination | HTML new / overwrite | PDF new / overwrite |
|---|---|---|
| `~/Desktop` | committed / committed | committed / committed |
| `~/Documents` | committed / committed | committed / committed |
| Home-folder root | committed / committed | committed / committed |
| `~/Documents/café` (NFC name) | committed / committed | committed / committed |

- Every export ended in the "Exported as HTML" or "Exported as PDF" notice that names the
  panel's folder, which is the writer's `.committed` outcome. Each new file is `0644`. Each
  overwrite went through the panel's Replace confirmation. It left a new inode holding
  the new content (checked in the HTML, and in the PDF's text through PDFKit), still
  `0644`.
- Before and after every export, a listing of each destination's top level (inodes,
  modes, sizes, hidden entries) and of the container's `tmp/TemporaryItems` shows one new
  or replaced leaf and nothing else. There was no "(A Document Being Saved By …)" folder
  and no staging residue. `tmp/TemporaryItems` changed at each export and was empty after
  it.
- `café` was made with NFC bytes (`63 61 66 c3 a9`). Its new file and its overwrite both
  committed with no `destinationAlias` refusal, and the folder name stayed NFC.
- Every panel was fresh: it opened in the document's folder with the default name, never
  at the previous destination. HTML and PDF panel Cancel and Print… Cancel showed no
  notice and wrote nothing (listings unchanged). Print… opened the standard panel with a
  one-page preview and no save panel first.
- One PDF went to a folder that was not meant: a misclick in the panel sidebar chose a
  Creative Cloud Files folder, and the export was written there, at exactly that panel
  URL. It was moved to the Trash at once.
- Exported files carry `com.apple.quarantine`, like any file a sandboxed app writes.
- A second run the same day used the same commit, rebuilt and re-signed the same way, and
  exported `a-overview.md`:
  - Modes, HTML and PDF, in a folder in `~/Documents`. Overwriting a `0640` and a `0755`
    file committed and kept `0640` and `0755`, with a new inode and the new content. A
    `0200` file was refused with "Nothing was written. The existing file can't be read
    (Permission denied, error 13)", the writer's `destinationUnreadable`. The old file
    and the container's staging folder were untouched.
  - An external volume, simulated by a 64 MB APFS disk image that macOS reports as
    external:
    - A subfolder: a new HTML file, its overwrite, and a new PDF all committed. Staging
      was in Foundation's `.TemporaryItems/folders.501/TemporaryItems/` at the volume
      root, on the same device, and was empty after each export. The subfolder gained
      only the leaves.
    - The root of a fresh volume: HTML ended `indeterminate` ("couldn't confirm the
      export … That file was not changed"). Nothing was published. Foundation had
      created `.TemporaryItems/` and `.TemporaryItems/folders.501/` in the chosen
      folder, and the notice listed both as not proven removed.
    - The volume root once `.TemporaryItems` exists: HTML and PDF were refused with
      "Nothing was written. Plainsong can't export safely to this location or volume",
      and the root gained no entry. The staging folder's modification time changed, so
      this fits the staging-inside-the-chosen-folder refusal.
  - A 64 MB exFAT disk image: HTML and PDF were refused with the same notice, and the
    volume gained no entry. The notice does not name the reason; the missing staging
    entry fits the early `unsupportedVolumeSemantics` check.
- Not run: iCloud Drive, a physical external drive, progress Cancel, keyboard-only and
  VoiceOver.

> **2026-09-29 D5 amendment:** Every bullet below that PR E's evidence checked was proven
> against the now-retired parent-anchored writer, so all five were reopened until PR E2
> re-proved them on the leaf-path mechanism: `RENAME_EXCL`/`RENAME_SWAP` publication,
> overwrite postflight, ownership inspection, uncertainty paths, and failure reporting.
> **PR E2 (2026-09-30)** re-proves them, and the rewritten sibling bullet, with the named
> tests in the PR E2 evidence below. The leaf-grant bullet stays open for PR F's owner smoke.

- [ ] A leaf-only grant is never widened implicitly:
  - the operation never opens or enumerates the chosen folder, and never gives it a new entry
    other than the leaf (a staging directory may lie below it only inside the app-private
    root, per D5 step 1's owner decision of 2026-09-30);
  - staging lives only in a same-device, operation-private item-replacement directory;
  - if that directory cannot be established, the operation fails without a direct-write or
    alternate-directory fallback.

  Mechanism evidence: the D5 amendment probe (owner, 2026-09-29). Production evidence:
  PR E2 tests plus PR F's owner smoke. PR E2 supporting evidence (a simulation, not a
  Powerbox grant): `testWriteOnlyParentPublishesWithoutEverOpeningTheChosenFolder` and the
  hosted `testWriteOnlyParentNeedsNoParentHandleForOwnership` (mode `0300` parent: its
  `open(O_RDONLY)` fails with `EACCES`; every writer call on the chosen folder is an
  `fstatat` or `getattrlist` metadata read, and no descriptor names it at any boundary),
  `testUnavailableItemReplacementDirectoryFailsClosedWithoutFallback`,
  `testStagingInsideTheAppPrivateRootIsAcceptedWhenTheChosenFolderIsItsAncestor` (a fake
  home and container layout). Open until PR F's owner smoke records a real save-panel grant,
  covering these cases under the real sandbox (record each outcome):
  - **The home-folder root (`~/x.html`)**, which exercises containment rule (b).
  - **An accented folder created with Terminal (`mkdir café`)**: export a new file into it, and
    an overwrite. Foundation can rebuild path-string URLs in NFD, so an NFC on-disk name may be
    falsely refused as `destinationAlias` by the byte-exact rule. The record decides whether
    NFC/NFD adoption is relaxed; that is an owner decision, not part of PR E2.
  - **An external volume's root**: unsandboxed, Foundation may create
    `.TemporaryItems/folders.<uid>/` at the volume root before the writer refuses. Record
    whether that happens under the sandbox.

  Recorded 2026-11-28 (the real-panel smoke above). Home-folder root: a new file and an
  overwrite committed. The staging directory lies below the chosen folder only inside the
  app-private root, as D5 step 1 allows, and the home folder gained only the leaf. `café`:
  a new file and an overwrite committed, with no `destinationAlias` refusal, so no NFC/NFD
  decision is needed for it. External volume, an APFS disk image: under the sandbox too,
  the first export to a fresh volume's root made Foundation create
  `.TemporaryItems/folders.<uid>/` in the chosen folder. The writer reported both
  folders as not proven removed (`indeterminate`, nothing published). Once they exist,
  every export to that root is refused with nothing written. So an export to a volume's
  root never succeeds, and the first attempt leaves those two folders there. That
  conflicts with the first clause above ("never gives it a new entry other than the
  leaf"). The owner decided on 2026-11-29 to refuse a volume root before Foundation is
  asked (D5), and #318 implements it. No real-panel run has recorded that refusal yet, so
  this box stays open.
- [x] New-file publication uses `RENAME_EXCL | RENAME_NOFOLLOW_ANY`, and owner-confirmed
  exact-regular-file replacement uses `RENAME_SWAP | RENAME_NOFOLLOW_ANY`, both by exact
  leaf path. Ordinary rename-overwrite and truncating direct writes are absent. These fail
  closed:
  - a symlink, directory, device, or other non-regular leaf;
  - a symlinked path component;
  - an observed identity or type race;
  - an unsupported extension;
  - cross-device staging;
  - a volume without exclusive or swap renaming;
  - a case, normalization, or firmlink alias of an existing leaf or of the parent folder;
  - an item-replacement directory that is the chosen folder or its direct child, or that lies
    inside the chosen folder outside the app-private root (D5 step 1, owner decision
    2026-09-30).

  *(Reopened 2026-09-29; re-proven by PR E2.)*
- [x] Overwrite postflight proves the leaf holds the writer bytes and the staged name holds
  the exact displaced panel-approved identity before cleanup. A mismatch reverses only
  after an exact two-name proof. Otherwise both identities remain, the exact leaf and
  item-replacement paths are reported, and success is impossible. *(Reopened 2026-09-29;
  re-proven by PR E2.)*
- [x] Source collisions reuse the authoritative App ownership inventory from Save Copy
  and mutations, including detached/recovery/indeterminate aliases; hard links and
  case/canonical aliases are rejected. *(Reopened 2026-09-29; PR E2 moved the adapter's
  identity, canonical spelling, and case sensitivity to leaf-path metadata. The hosted
  tests run outside the sandbox, as PR E's did.)* Precisely:
  - the destination spelling is proven kernel-canonical before ownership runs (`F_GETPATH`
    of an existing leaf; `getattrlist(ATTR_CMN_FULLPATH)` of a new leaf's parent), so any
    case, normalization, or firmlink alias of the selected path is refused as
    `destinationAlias`;
  - the inventory then matches hard links by `st_dev`/`st_ino` and locations by full-path
    alias keys (NFC, plus case folding on a case-insensitive volume) against that canonical
    spelling;
  - owned URLs are compared in the spelling the App retained: descriptor-derived for
    anchored locations, and as stored for context-only URLs.
- [x] The writer creates only its selected leaf and one staged file in its accepted
  item-replacement directory. A clean outcome proves the staged file and returned directory
  absent. This does **not** promise that Foundation creates no shared ancestor: unsandboxed
  exports to an external APFS volume root can leave `.TemporaryItems/folders.<uid>/` before
  containment refuses the returned directory. Metadata-only before/after observations cover
  those two paths and the selected-folder descendants leading to an injected app-private root.
  A new, replaced, or relevant unobservable ancestor produces `.indeterminate` with its exact
  `unprovenDirectoryURLs`, even after the operation-private directory was removed or the
  Foundation provider threw. Those ancestors are never deleted by the writer. Existing ancestors
  whose identities remain unchanged are preserved without being attributed to this operation.
  No delivered sibling, recovery journal, bookmark, retry/fallback destination, or second
  artifact is intentionally created. The existing temporary-folder namespace test and fake
  container test prove their fixture-specific no-extra-entry observations; actual sandbox
  save-panel grants and external-volume no-extra-entry observations remain open under the
  leaf-grant bullet above. *(Review correction, 2026-10-01.)*
- [x] Namespace/cleanup uncertainty is reported with the exact leaf and item-replacement
  paths, and is never called an identity-atomic non-commit or a clean success. If the
  user's displaced original is left inside the app container, the report says so.
  *(Reopened 2026-09-29; re-proven by PR E2 at the writer level. PR F owns the
  user-visible wording.)*
- [x] Write failure/uncertainty is reported as failure and cannot be presented as a
  complete artifact. *(Reopened 2026-09-29; re-proven by PR E2 at the writer level.)*
- PR E2 evidence (leaf-path writer, 2026-09-30; `swift test --package-path
  Packages/WorkspaceKit` and the hosted `ExportDestinationOwnershipAppTests`). The writer
  (`ExportArtifactWriter` in WorkspaceKit) proves the leaf with
  `fstatat(AT_FDCWD, …, AT_SYMLINK_NOFOLLOW_ANY)` of the parent path and the exact leaf path,
  opens an existing leaf with `O_NOFOLLOW_ANY` only to require its `F_GETPATH` spelling to
  equal the selected spelling (for a new leaf, the parent's `getattrlist(ATTR_CMN_FULLPATH)`
  spelling must equal the selected parent spelling), stages one file in Foundation's
  item-replacement directory (compared with the chosen folder by identity before any other
  use, never opened, canonical `getattrlist` spelling, same `st_dev`, containment per D5
  step 1), and publishes with `renameatx_np(AT_FDCWD, staged, AT_FDCWD, leaf, …)`. Removals
  use `unlinkat(…, AT_SYMLINK_NOFOLLOW_ANY)`. It returns `.committed` only
  when the leaf holds the staged identity and byte count, any displaced original was unlinked,
  and the staged name and the directory are proven absent; `.notCommitted` only when nothing
  was published (or a swap was provably reversed) and no operation entry remains; otherwise
  `.indeterminate` with the exact selected URL, staged-file URL, item-replacement directory
  URL, unproven shared-ancestor URLs, residue contents (displaced original, writer bytes, or unknown), and
  `residueIsInPurgeableTemporaryFolder`.
  - Publication: `testNewLeafPublishesWithExclusiveRenameAndRemovesStaging`,
    `testConfirmedOverwriteSwapsExactIdentityAndKeepsTheDisplacedMode` (an outside hard link
    keeps the displaced bytes; Q3 mode kept), `testNewLeafModeIsTheUmaskDefault` (Q3),
    `testOverwriteKeepsPermissionBitsButNeverSpecialBits` (Q3 hardening: `04755` becomes
    `0755`, `0640` stays `0640`),
    `testInspectDestinationReportsNewLeafAndPanelApprovedIdentity`,
    `testLeafInspectionComesFromLeafPathMetadata`,
    `testUbiquitousDestinationPublishesInsideFileCoordination` (Q1, injectable ubiquity; a
    coordination failure publishes nothing). Q1's real `NSFileCoordinator` branches, not
    mocked:
    - `testCancelledCoordinationPublishesNothing`: the coordination error branch, via a
      cancelled coordinator; deterministic.
    - `testCoordinatedMoveWhileWaitingIsRefusedByTheAccessorURL`: a byte-exact accessor-URL
      mismatch from a second real coordinated writer that moves the leaf. It releases that
      writer after a timed margin, because no signal is observable that shows the export is
      waiting.
  - Refusal matrix: `testSymbolicLinkLeafIsRefusedForBothDispositions`,
    `testSymbolicLinkPathComponentIsRefused` (final and intermediate component),
    `testSymlinkedComponentAtThePublishBoundaryIsRefusedByRenameNoFollowAny` (the kernel
    flag itself, after the re-proof passed), `testDirectoryAndFIFOLeavesAreRefusedAsNonRegular`
    (device nodes cannot be created unprivileged; the FIFO exercises the same refusal),
    `testUnsupportedExtensionsAndInvalidURLsWriteNothing`,
    `testDispositionMismatchesAreRefusedBeforeStaging`,
    `testCaseAndNormalizationAliasOfExistingLeafIsRefused`,
    `testFirmlinkCaseOrNormalizationSpellingOfTheParentIsRefused` (a new leaf's parent,
    proven by `getattrlist` without an open),
    `testSymlinkSwappedInBeforeTheParentSpellingObservationIsRefused` (spelling, identity, and
    type come from one observation), `testPathAttributeReplyParsingIsStrict`,
    `testMissingOrUnsearchableParentFailsBeforeAnyWrite`,
    `testUnsupportedVolumeCapabilitiesFailClosedBeforeStaging` (keys read from the parent URL
    for a new leaf, the leaf for an overwrite), `testRealVolumeKeysReportBothRenameSemanticsOnTheTestVolume`,
    `testCrossDeviceItemReplacementDirectoryIsRefusedWithoutCopyFallback` (a real devfs/data
    volume pair), `testItemReplacementDirectoryInsideTheChosenFolderIsRefusedAndRemoved`
    (Foundation's sibling fallback, a deeper directory, and the chosen folder itself, which is
    never removed, opened, or read except by metadata),
    `testStagingInsideTheChosenFolderOutsideRuleBIsRefused` (a chosen folder equal to or inside
    the private root, a root reachable only through a symlink, a directory outside the root),
    `testDirectChildAndTheChosenFolderItselfAreRefusedWithoutOpeningIt`,
    `testNilPrivateRootKeepsRefusingStagingInsideTheChosenFolder`,
    `testPrivateRootMustExistBeforeStagingBegins` (proven before Foundation is asked),
    `testIdentityAndTypeRacesBeforePublicationFailClosedWithoutTouchingRacer`
    (including a replaced parent directory),
    `testRaceAtTheFinalPublishBoundaryNeverOverwritesTheRacerOrClaimsSuccess`,
    `testOwnershipRefusalWritesNothingAndReceivesTheLeafInspection`,
    `testCancelledOperationWritesNothing`.
  - Fault injection (staging create/write/chmod/fsync, publish, postflight, two-name proof,
    reverse swap, reversal proof, displaced unlink, staged unlink, removal proof, `rmdir`):
    `testStagingCreateWriteChmodAndSyncFailuresLeaveTheDestinationUntouched`,
    `testRealStagingCreateDenialIsNotPermittedWithoutFallback` (real `EACCES`),
    `testPublishFailuresRemoveStagingAndLeaveTheDestinationUnchanged`,
    `testPostflightMismatchReversesTheSwapOnlyAfterAnExactTwoNameProof`,
    `testNewLeafPostflightMismatchIsIndeterminateAndNeverUnlinksTheLeafByPath`,
    `testReverseSwapFailurePreservesBothIdentitiesAndReportsExactPaths`,
    `testDisplacedUnlinkFailureReportsTheOriginalInThePurgeableTemporaryFolder`,
    `testStagingDirectoryRemovalFailureIsNeverSuccessOrACleanNonCommit`,
    `testUnpublishedStagedFileThatCannotBeRemovedIsReportedExactly`,
    `testCommittedNewLeafRequiresTheStagedNameProvenAbsent`,
    `testRemovalNeverFollowsASymlinkedStagingComponent` (the staged unlink and the `rmdir`),
    `testStagingDirectoryThatCannotBeCanonicalizedIsRemovedOrReported`,
    `testRefusedStagingDirectoryThatCannotBeRemovedIsReportedExactly`,
    `testUnobservableReturnedDirectoryIsReportedNotCalledAbsent`,
    `testUnavailableItemReplacementDirectoryFailsClosedWithoutFallback` (only proven absence is
    a clean non-commit), `testParentSpellingObservationFailureAtPreflightWritesNothing`,
    `testParentSpellingObservationFailureAtTheReproofPublishesNothing`,
    `testPrivateRootObservationFailureLeavesOnlyRuleA`.
  - Namespace and lifetime: `testNoEntryOtherThanTheLeafIsEverCreatedInTheChosenFolder`
    (directory snapshots at every boundary; exactly one staged file, outside the chosen
    folder), `testWriteOnlyParentPublishesWithoutEverOpeningTheChosenFolder`,
    `testFoundationReturnsDistinctStagingDirectoriesOutsideSelectedTemporaryFolderOnSameDevice`,
    `testWriterReleasesEveryDescriptorAfterEachOutcomeKind`,
    `testStagingInsideTheAppPrivateRootIsAcceptedWhenTheChosenFolderIsItsAncestor` (at every
    boundary the fake home folder holds only its prior entries and the leaf).
  - Ownership (hosted `ExportDestinationOwnershipAppTests`; the App adapter
    `App/AppState+ExportDestinationOwnership.swift` re-derives the writer's
    `ExportArtifactLeafInspection` and requires equality, then walks the Save Copy owner
    inventory (hard links by `st_dev`/`st_ino`, locations by full-path alias keys under the
    volume case flag) and the mutation owner URLs; every refusal test first proves an
    unowned control is permitted): all PR E cases, now driven by the leaf inspection —
    `testHardLinkToCachedAnchoredSessionIsRefusedAndNothingIsWritten`,
    `testHardLinkToEveryUnanchoredManagedOwnerIsRefused`,
    `testCaseAliasOfMissingDetachedSessionIsRefused`,
    `testQuarantinedIndeterminateSaveCopyDestinationIsRefused`,
    `testLiveWorkspaceMutationRecoveryCandidateAndItsCaseAliasAreRefused`,
    `testTextRecoveryOriginalAndContextOnlyOwnersAreRefused`,
    `testSubfolderExportCollidingByHardLinkIsRefusedAcrossRootAuthorities`,
    `testSubfolderCaseAliasOfOwnedMissingFileIsRefusedByFullPathComparison`,
    `testRecoveryStoreLoadFailureRefusesEveryExportDestination`,
    `testUnownedDestinationCommitsAndOnlyAFileLessSourceIsExempt`,
    `testDisagreeingWriterInspectionIsRefused` — plus
    `testWriteOnlyParentNeedsNoParentHandleForOwnership` (the retired parent-anchored
    inspection throws there; the leaf-path adapter refuses the hard link and commits the
    control), `testFirmlinkSpellingOfAnOwnedMissingDestinationIsRefused` (refused as an alias
    before ownership; the canonical spelling is refused by the inventory), and
    `testExportAppPrivateRootValidatesInjectedContainerIDAndHomeSuffix`.
- PR E evidence (historical: the parent-anchored writer, retired for panel destinations by
  the 2026-09-29 D5 amendment; its hosted App ownership tests ran outside the sandbox and
  used parent-descriptor inspection). Writer level, headless: `ExportArtifactWriter` in WorkspaceKit reuses the
  audited `WorkspaceAnchoredFileSystem` staging/`RENAME_EXCL`/`RENAME_SWAP`/postflight/
  reverse-swap/cleanup primitives and returns `.committed` only when the writer bytes are
  durable and the staging name is re-proven empty; every other result is `.notCommitted`
  (destination proven in or restored to its pre-operation state, no operation entry left;
  a rollback may have briefly published writer bytes) or `.indeterminate` (exact selected
  URL, typed destination state, exact residue/staging URL, and whether a retained entry
  holds the user's displaced original or the writer's bytes). Publication:
  `testNewLeafPublishesWithExclusiveRenameAndProvesStagingAbsent`,
  `testConfirmedReplacementSwapsExactIdentityWithoutTruncatingDisplacedInode` (an outside
  hard link keeps the displaced bytes), `testInspectDestinationReportsNewLeafAndPanelApprovedIdentity`.
  Refusal matrix: `testSymbolicLinkDestinationIsRefusedForBothDispositions`,
  `testSymbolicLinkInParentPathIsRefused` (`O_NOFOLLOW_ANY` on the literal parent),
  `testDirectoryAndFIFODestinationsAreRefusedAsNonRegular` (device nodes cannot be created
  unprivileged; the FIFO exercises the same non-regular refusal),
  `testUnsupportedExtensionsAndInvalidURLsWriteNothing`,
  `testDispositionMismatchesAreRefusedBeforeStaging`,
  `testCaseAndNormalizationAliasOfExistingLeafIsRefused`,
  `testMissingParentAuthorityFailsBeforeAnyWrite`,
  `testDeniedStagingCreateIsNotCommittedWithoutAnyFallbackWrite` (real `EACCES` and
  `EPERM` staging denials),
  `testUnsupportedVolumeSemanticsFailClosedBeforeStaging`,
  `testProbedVolumeCapabilitiesReportExclusiveAndExchangeRenameOnTestVolume`,
  `testIdentityAndTypeRacesAfterInspectionFailClosedWithoutTouchingRacer`,
  `testRaceAtFinalPublishBoundaryNeverOverwritesRacerOrClaimsSuccess`,
  `testOwnershipRefusalWritesNothingAndReceivesTheWritersInspection`,
  `testCancelledOperationWritesNothing`. Fault injection at staging create/write/fsync,
  publish, postflight read, parent sync, reverse swap, and cleanup:
  `testStagingCreateWriteAndSyncFailuresProveDestinationUntouched`,
  `testPublishFailuresRemoveStagingAndLeaveDestinationUnchanged`,
  `testPostflightReadAndParentSyncFailuresRollBackToProvenNonCommit`,
  `testReverseSwapFailurePreservesBothIdentitiesAndReportsExactPaths`,
  `testReverseSwapSyncFailureReportsRestoredDestinationAndRetainedWriterStaging`,
  `testCreatedDestinationRollbackFailureIsIndeterminateAndKeepsWriterBytes`,
  `testDisplacedCleanupFailuresAreIndeterminateEvenThoughWriterBytesArePublished`,
  `testUnexpectedDisplacedEntryPreventsReverseSwapAndPreservesBothIdentities`. Lifetime:
  `testCommittedNewLeafRequiresStagingNameProvenAbsent`,
  `testWriterReleasesEveryDescriptorAfterEachOutcomeKind`. Ownership (hosted
  `ExportDestinationOwnershipAppTests`, App adapter
  `App/AppState+ExportDestinationOwnership.swift` over the Save Copy and mutation
  inventories; every refusal test first proves an unowned control is permitted):
  current/cached anchored and hard link `testHardLinkToCachedAnchoredSessionIsRefusedAndNothingIsWritten`;
  cached/retired/editor-bound unanchored hard links `testHardLinkToEveryUnanchoredManagedOwnerIsRefused`;
  detached case alias `testCaseAliasOfMissingDetachedSessionIsRefused`; quarantined
  indeterminate Save Copy `testQuarantinedIndeterminateSaveCopyDestinationIsRefused`; live
  `workspaceMutationRecoveries` candidate and its case alias
  `testLiveWorkspaceMutationRecoveryCandidateAndItsCaseAliasAreRefused`; pending text-recovery
  `originalURL` plus context-only URL owners (`lastKnownDiskHashes`, `detachedSessionURLs`)
  `testTextRecoveryOriginalAndContextOnlyOwnersAreRefused`; export into a workspace subfolder,
  whose parent is a different root authority, colliding by hard link
  `testSubfolderExportCollidingByHardLinkIsRefusedAcrossRootAuthorities` and by case alias
  through the Save Copy full-path comparison
  `testSubfolderCaseAliasOfOwnedMissingFileIsRefusedByFullPathComparison`; recovery-store
  load failure `testRecoveryStoreLoadFailureRefusesEveryExportDestination`; source exemption
  only for a file-less source `testUnownedDestinationCommitsAndOnlyAFileLessSourceIsExempt`;
  writer/App inspection disagreement `testDisagreeingWriterInspectionIsRefused`. Not
  separately exercised: a restored (promoted) text-recovery session, whose unavailable proof
  makes the inventory refuse every export destination, as it refuses Save Copy.
- Historical, superseded by the 2026-09-29 amendment. Sibling bullet left unchecked for owner reading:
  `testAtMostOneOperationSiblingExistsAtEveryObservedBoundary` proves at most one operation
  sibling at every observed boundary of a successful replacement or new leaf, and success
  proves both names clear. The audited cleanup, however, renames the displaced inode from
  the staging name to a second random `.plainsong-cleanup-*` name before unlinking it, and
  an uncertain cleanup can leave that second name holding the user's original (reported
  exactly, `testDisplacedCleanupFailuresAreIndeterminateEvenThoughWriterBytesArePublished`).
  Checking this bullet requires the owner to accept that the cleanup name is the same
  staging file under a second randomized name.
- Resolved 2026-09-29: PR F's owner smoke answered the Powerbox question. A real
  save-panel leaf grant does **not** authorize parent-anchored sibling staging:
  `~/Desktop` and `~/Documents` were refused with `parentAuthorityUnavailable` and nothing
  was written. D5 is amended to item-replacement staging plus exact-leaf publication (see
  the D5 amendment evidence). The 2026-11-28 entry at the start of E6 records the
  subsequent closure of the fresh-panel-URL bullet.

### E7 — App / File-menu UX and side-effect isolation

- [x] HTML: the actual File menu contains one Export as HTML… item after Save,
  with no top-level Export menu and an empty key equivalent. Availability requires a
  file-backed `.md`/`.mdx` and a document window. The declaration places the command
  after `.importExport`; the native menu test also checks before Print when present.
- [x] PDF/Print command availability and menu smoke (PR G).
- [x] HTML: fresh save panels are configured for `.html`, sanitized title/basename defaults,
  directory creation, and accessibility. Destination/presentation seams prove cancellation
  and document isolation; real sheet/Powerbox/bookmark lifetime acceptance stays under E6.
- [x] PDF panel defaults (PR G), and owner verification of the real HTML panel (E6).
  Checked 2026-11-28 on the real-panel smoke under E6. Both panels opened in the
  document's folder. Each offered the sanitized title as the name, with the base name
  selected: `Smoke- export-test.html` or `.pdf` from `Smoke: export/test`. Each showed
  the extension, an Export button, and New Folder.
- [x] HTML: progress/Cancel, render/MDX/resource errors, placeholder counts, every writer
  failure group, and indeterminate paths have accessible word/symbol feedback.
- [ ] PDF failure/Print cancellation feedback (PR G); keyboard/VoiceOver owner smoke.
  Recorded 2026-11-28 in the E6 real-panel smoke: PDF failure notices for
  `destinationUnreadable` and for an unsupported location, and Print… Cancel with no
  notice. Keyboard and VoiceOver remain, so the box stays open.
- [x] HTML success/cancel/failure/indeterminate leaves text, selection, editor/visible-preview
  scroll/DOM/theme, dirty/saved baseline, identity, recents, tree and recovery state unchanged.
- [x] PDF/Print side-effect isolation (PR G).
- Evidence: `ExportHTMLCommandAppTests.testAvailabilityRequiresMarkdownOrMDXAndADocumentWindow`,
  `testFileMenuContainsExportInTheImportExportSlotWithoutAShortcut`,
  `testSettingsAndAboutCannotBecomeExportSheetParents`,
  `testConfiguredFreshSavePanelsReadRequestDefaultsAndCancelWithoutRetainingDestination`,
  `testFilenameSanitizerRemovesLeadingDotsAndBoundsUTF8WithoutSplittingCharacters`,
  `testProgressResultAndErrorAreAnnouncedOnceAndCancelIsSilent`,
  `testUntitledDocumentIsRefusedBeforeAnyPanel`,
  `testPanelDefaultsSanitizeTitlesAndFallBackForInvalidOrEmptyFrontmatter`,
  `testEveryInvocationRequiresAFreshPanelResultAndNeverReusesACancelledDestination`,
  `testUnavailableOwnershipAndRecoveryLoadFailureRefuseBeforeThePanel`,
  `testInjectedWriterOutcomesTravelThroughTheCommandWithoutPublishing`, and
  `testSuccessCancelFailureAndIndeterminateLeaveEditorPreviewAndDocumentStateUnchanged`.
  `testExportPanelFocusChangesDoNotFlushTheDirtySavedBaseline` proves the export sheet
  does not trigger a focus-loss Save and normal focus autosave still runs afterwards.
  `ExportHTMLFeedbackAppTests` covers every writer failure group and its accessibility
  label, cancellation/supersession, every destination/residue state combination with exact
  paths, purgeable displaced-original recovery text, and the safe DEBUG preview.
  `ExportHTMLOmissionCountTests` proves authored lookalikes cannot inflate the count.
  The Phase A `AppState+Autosave.swift` change only moved `SessionBackgroundTask`; it is
  no longer in the main diff after merging E2. Phase B does not suspend timer/explicit/
  termination autosave. Its focus-notification guard applies only while choosing an
  export destination: this is the narrow export-panel exception to `project-reference.md` §4 autosave
  on window resign; ordinary focus autosave resumes afterwards.
  PDF/Print: `testAvailabilityMatchesHTMLAndUntitledRefusesBeforeAPanel`,
  `testFileMenuHasExactlyOnePrintWithCommandP` (Print… replaces the system group on ⌘P;
  Page Setup… is dropped per B1),
  `testPDFPanelDefaultsUseTheSanitizedTitleAndAFreshPanel`,
  `testPDFCancelAndPrintCancelWriteNothing`,
  `testPrintFocusDoesNotFlushTheDirtyBaseline`, and
  `testPDFAndPrintLeaveEditorPreviewAndDocumentStateUnchanged`.
  The 2026-11-28 E6 smoke verified the defaults in both real save panels. Keyboard
  and VoiceOver acceptance stay on the owner checklist.

### E8 — Format, content, theme, and layout matrix

- [x] HTML: named `export-f-markdown.md`, `export-f-mdx.mdx`, and `math.md` cover
  frontmatter, GFM, KaTeX, highlighted code, Mermaid, task checkboxes, eligible/missing/
  remote images, and MDX placeholders.
- [x] HTML: Source-only, source+preview and Experimental WYSIWYG have content-equivalent
  static HTML for each deterministic snapshot/resource/theme combination.
- [x] PDF/Print content/theme matrix.
- [x] D4 pagination contracts (PR G).
  The 2026-10-10 X1/X2/Y1/X3 re-check is superseded by the revised Phase 3
  pagination contracts and is not evidence for this gate.
- [x] HTML: light, dark and resolved-system themes are frozen at invocation without
  mutating the visible preview.
- [x] PDF/Print theme matrix (PR G).
- [x] HTML: render errors and MDX stale-last-good DOM fail rather than exporting old content.
- Evidence: `testNamedMarkdownAndMDXFixturesAreEquivalentAcrossLayoutsAndFreezeAllThemes`
  runs 18 product-command cases (two formats × three layouts × three themes), comparing
  content with only generated Mermaid numeric IDs normalized; it asserts placeholders,
  embedded images, task inputs, tables, highlighted fences, math/fonts and SVG.
  `testMathFixtureExportsThroughTheProductCommand` uses the real `Fixtures/math.md`.
  `testThemeChangesWhilePanelIsOpenDoNotChangeTheInvocationTheme` proves the frozen theme.
  `testMDXSyntaxErrorFailsWithoutWriting` and PreviewKit's
  `testMDXSyntaxErrorFailsInsteadOfExportingLastGoodDOM` prove failure, never prior content.
  D4's BLOCKING 1/2 and MEDIUM 1/2 regressions passed before this re-check:
  `ExportPDFPagePlannerContractTests.testGapOwnershipAroundTheHardBudgetForPDFAndPrint`,
  `test286000PointRunKeepsTheHardBudgetMinus18RowAnd16PointGapsTogether`,
  `test286200PointLeadingGapNeverBecomesAWhitespaceOnlyPage`,
  `testWhitespaceSeparatedWideRunsKeepTheirOwnPagesAndWidths`,
  `testG3ChecksTheWideBoxAtItsOwnCaptureWidth`,
  `testOversizeBoxReportsItsOwnCaptureWidthAndHeight`,
  `ExportPDFPagePlannerTailTests.testPaintedTailFitsAndBacksOffToTheLastInterval`,
  `ExportPDFPagePlannerTailTests.testPaintedTailUsesASliverAfterBackoffCannotHoldIt`, and
  `ExportPDFPagePlannerRegressionTests.testSeed551550976DoesNotEmitTheLeadingGapAsABlankPage`;
  hosted `ExportPDFWideRunsEdgeAppTests.testOversizeCaptureAreaBoxFailsTypedAndWritesNothing`,
  `ExportPDFWideRunsAppTests.testQuoteListTableShapeLeavesNoBlankTail`,
  `ExportPrintWideRunsAppTests.testQuoteListTableShapePrintsNoBlankSheets`,
  `ExportPDFWideRunsEdgeAppTests.testTableAndLongCodeLineUseTheirOwnWidthsAndWritePDF`,
  `ExportPrintWideRunsAppTests.testAdjacentWideCodeBlocksUseDistinctA4SheetWidths`,
  and `ExportPDFPaintedTailAppTests.test683And684LineCodeBlocksEndAtPaintedBottom`;
  package `ExportPDFPaintedTailTests.testPaintedCodeEndsAt683And684LineMeasurementsAndReportsStaleHeight`.
  PDF: `testThemesAndLayoutsProduceTheSamePDFText` (three themes × three layouts, one text),
  `ExportPDFMatrixAppTests.testPDFAndPrintMatrixAcrossThemesAndFixtures` (three named
  fixtures × three themes × both products; PDF freezes the resolved invocation theme,
  Print renders light under every preference),
  `testWideTableCodeMathAndMermaidStayInsideTheCapture`,
  `testWideButFittingCaptureIsNotScaled`,
  `testOverMaximumWidthScalesInPDFSpaceWithEveryColumnOnce` (a contained width greater
  than 20,000 pt measured and captured at full size, scaled in PDF space), and
  `testProductionTallCaptureKeepsEverySentinelOnceInOrder` (A1 variable-height pages,
  every sentinel once). `ExportPDFAcceptanceAppTests` captures every named fixture plus
  generated 700-item list, 800-line code, and 2000-row table sources with every marker
  once and every page inside the default user space. `ExportPDFPagePlannerTests`,
  `ExportPDFPagePlannerWidthTests`, `ExportPDFPagePlannerRunTests`,
  `ExportPDFPagePlannerGapTests`, and
  `ExportPDFPagePlannerPrintRunTests` pin the invariants on synthetic geometry: safe
  breaks between line boxes, items, and table rows, per-page width and scale (only a
  page whose own content overflows widens/shrinks), wide-run mandatory breaks and
  snapping, distinct whitespace-separated runs, ordered gap ownership with a
  span-free skip fallback (no whitespace-only page), the
  capture-area-capped hard budget, the soft Print aspect budget with
  atomic-run extension, the hard cap's typed `oversizeAtomicBox` and
  `oversizeCaptureArea`, and landscape
  aspecting. Per-page width is exercised hosted by
  `ExportPrintPaginationAppTests.testWideTableWidensOnlyItsPrintPages`, wide-run
  isolation by `ExportPDFWideRunsAppTests` and `ExportPrintWideRunsAppTests`,
  the C2 warning by `ExportPDFShrunkPagesAppTests`, and the M2 persistence
  subset by `ExportPrintPaginationAppTests.testPrintJobSettingsDoNotPersistBeyondPageSetup`
  with `testPrintPanelChoicesPersistOnlyWhenTheRunCompletes`.
  The 2026-10-06 note that a hosted capture wider than about 14,000 pt terminates the
  web process is revised per the D4 amendment: the A1 full-size path does not
  reproduce it for width alone — the 2026-10-09 probing brackets termination at a
  ~2³⁰ px² raster bound, which the halved `captureAreaBudget` stays under — so the
  over-maximum factor is exercised hosted rather than only
  unit-pinned (`testPageScaleShrinksOnlyPastTheMaximum` still pins the formula).

### E9 — Accessibility, performance, security, and regression

- [x] HTML: identifier constants are distinct; notice/progress labels cover every mapped
  error group. The configured AppKit save panel exposes its native `save-panel`
  identifier and receives the requested spoken label; a custom panel identifier is not claimed.
  SwiftUI-to-NSMenuItem/banner identifier delivery remains owner UI acceptance.
  Named evidence:
  `testStopReasonsHaveDistinctAccessibleMessagesAndStableControls`,
  `testEveryWriterFailureMapsToAnActionableAccessibleGroup`, and
  `testIndeterminateStatesAndEveryResidueReportRecoveryPathsWithoutClaimingSuccess`.
- [ ] Keyboard-only HTML acceptance; PDF/Print accessibility and keyboard flows (owner/PR G).
  PDF/Print identifier constants are distinct in
  `testAvailabilityMatchesHTMLAndUntitledRefusesBeforeAPanel`. Keyboard and VoiceOver
  remain owner checklist items. PDF capture time and memory are **pending idle-machine run**.
- [x] Measure the production offscreen path with a large document, code-heavy/KaTeX/
  Mermaid fixture, and many bounded raster assets in Debug and Release before freezing
  any export-specific wall-clock or memory budget.
- [x] Export typing isolation and the existing < 16 ms typing budget during export
  **(owner-accepted exception for PDF's failed G2 first-keystroke clause, 2026-11-28).**
  `AppBackedEditorPerformanceTests/testTypingStaysIsolatedFromActiveHTMLAndPDFExport`
  (testable Release, `main` at `15ec386f`) passed G0 and G1 for both products and
  G2 for HTML. PDF's first-keystroke p95 was 30.87 ms. The owner accepted that
  exception and the measured main-thread work during export. See “E9 typing
  isolation owner acceptance — 2026-11-28”.
- [ ] PR #396 revision cancellation and sustained typing. Run
  `Scripts/run-export-html-e9.sh --typing Release` for both products. The
  [proposed workloads and evidence requirements](decisions/2026-12-20-export-render-and-typing.md)
  separate edits that must cancel a stale export from edits that must let it
  finish. The November 28 exception above applies to the recorded run only.
  The [four cases passed locally](perf/2026-12-20-export-render-and-typing.md#typing-while-an-export-is-active).
  The [follow-up comparison](perf/2026-12-21-export-diagrams-and-input.md)
  also includes the first local write and all active deadlines. Keep
  the three positions after a cancelling edit and compare all 32 fixed
  short PDF deadlines, including input after either operation finishes.
  A [comparison in two host roles](perf/2026-12-22-export-typing-host-role.md)
  passed its three checks, two of which allow up to 1 ms over `main`, with the
  test host held in the scheduling role of the app in front. With the host left
  alone, typing 160–600 ms after a short PDF export is still slower than on
  `main`. In either role a Return key can wait while the renderer exits, which
  is new in #396. The Release typing run passed G0–G2 for `64243444` merged
  with `main` at `a102dcd3`, but its checks see neither of these two costs.
  The workload decision, evidence against a typing regression and physical
  typing acceptance remain open.
- [x] Existing preview protocol, asset containment, MDX sanitizer, theme, render,
  scroll-sync, Save/Save Copy, and workspace mutation/recovery suites remain green.
- [x] Dependency manifests are unchanged.
- PR E evidence: `git diff origin/main -- '*Package.swift' '*Package.resolved'
  'preview-src/package*.json' project.yml` is empty for the writer PR. The full
  WorkspaceKit suite (Save/Save Copy/mutation/recovery write primitives) and the hosted
  App Save Copy/mutation suites stay green with the writer and adapter; the remaining
  preview/render/scroll suites and measured evidence stay open for PR G.
- PR E2 evidence: `git diff 1c3a4d7 -- '*Package.swift' '*Package.resolved'
  'preview-src/package*.json' project.yml` is empty. The full WorkspaceKit suite and the
  hosted `ExportDestinationOwnershipAppTests`, `AppStateTests`,
  `AppStateWorkspaceDataIntegrityTests`, `AppStateSessionStateCleanupTests`, and
  `WorkspaceMutation{Operation,Text}RecoveryStoreTests` stay green with the leaf-path writer,
  the restored pre-PR-E write primitive, and the extracted Save Copy owner walk.
- Regression evidence (2026-11-17): CI run 43696370006 on the `main` push of `f664c5af`
  (2026-11-15) contains every export PR and passed every job. Its logs record 2,869
  passed XCTest cases, 0 failed and 36 skipped (30 opt-in probes and 6 platform or
  volume gates: five macOS 27 split-shell cases and one case-sensitive-volume Save Copy
  case), plus 231 of 231 vitest
  cases in 25 preview-src files. Every macOS XCTest class at that commit passed in it,
  apart from the `SharedRootAppTestCase` base class, which runs through its subclasses.
  The named suites, all passed in that run:
  - preview protocol: `protocol.test.ts`, `PreviewBridgeTransportTests`,
    `ExportHTMLProtocolTests`, `ExportHTMLBridgeDecodingTests`;
  - asset containment: `PreviewKitTests` (the `asset://` `../` and symlink cases),
    `SVGAssetContainmentTests`, `PreviewAssetFenceTests`, `ExportResourceResolverTests`,
    `asset-path.test.ts`;
  - MDX sanitizer: `pipeline.test.ts`, `preview-regressions.test.ts`;
  - theme: `export-html.test.ts`, `CustomThemeValidationTests`,
    `MarkdownSyntaxThemeCustomTests`;
  - render: `PreviewRenderDispatchTests`, `PreviewRenderDispatchHostedTests`,
    `PreviewRenderingRegressionTests`, `segmented-render.test.ts`,
    `segmented-render-fallbacks.test.ts`;
  - scroll sync: `scroll-sync.test.ts`, `scroll-index.test.ts`,
    `PreviewScrollDeliveryTests`, `EditorPreviewScrollCoordinatorTests`;
  - Save/Save Copy: `WorkspaceKitTests`, `AppStateTests`,
    `AppStateWorkspaceDataIntegrityTests`, `AppStateSessionStateCleanupTests`,
    `ExportDestinationOwnershipAppTests`, `AppStateSaveAsTests` (40 `…SaveCopy…` cases
    across them);
  - workspace mutation/recovery: `WorkspaceMutationOperationRecoveryStoreTests`,
    `WorkspaceMutationTextRecoveryStoreTests`, `WorkspaceAnchoredItemMutationTests`.

### PR F Phase B verification — 2026-10-01

- PreviewKit: 71 tests, zero failures, including the new interceptor and two omission tests.
- WorkspaceKit: 351 tests, zero failures; writer execution/authority are unchanged.
  The only WorkspaceKit addition is public construction of the immutable uncertainty
  result for the DEBUG wording preview; it grants no filesystem authority.
- Hosted App slices after formatting: 410 tests, one expected skip, zero failures.
  `ExportHTMLCommandAppTests` 24; `ExportHTMLFeedbackAppTests` 5;
  App `ExportHTMLOfflineTests` 1; `ExportDestinationOwnershipAppTests` 14;
  `AppStateTests` 176 (one case-sensitive-volume skip on this case-insensitive volume);
  `AppStateWorkspaceDataIntegrityTests` 129; `AppStateSessionStateCleanupTests` 6;
  `WorkspaceMutationOperationRecoveryStoreTests` 46;
  `WorkspaceMutationTextRecoveryStoreTests` 9.
- `Scripts/check-export-sandbox-root.sh` passes with the production default root, nil-root
  refusal, no unauthorized outside write, and no surviving operation paths.
- Preview JS: `npm run typecheck` passes; `npm test` passes 127 tests in 16 files.
- Pinned `make lint`: exit 0, 310 warnings, zero serious violations.
- Locked `make build` passes; `git diff --check` passes.
- No production dependency or bridge change; preview source and committed bundle remain
  byte-unchanged. `project.yml` only adds test fixture resources.
- The three E9 probes compile and skip without opt-in (three skips, zero failures).
  Final locked idle checks found load 35.84 (Debug) and 35.21 (Release); both exited 75
  without measuring. Exact commands and pending items are recorded in `docs/perf-log.md`.
- E9 probes are opt-in and run last under the common lock and idle check. Debug/Release
  export/RSS, active-export typing and 64 MiB synchronous writer are pending an idle
  machine. Real iCloud evicted-leaf/coordination timing, physical-input evidence,
  keyboard-only acceptance and the E6 Powerbox cases remain owner work. No budget is frozen.

### PR F review follow-up — 2026-10-02

- PreviewKit: 71 tests; WorkspaceKit: 351 tests; zero failures and no skips.
- Locked targeted hosted run: 54 App tests, zero failures and no skips:
  `ExportHTMLCommandAppTests` 31, `ExportHTMLFeedbackAppTests` 5,
  App `ExportHTMLOfflineTests` 1, `ExportDestinationOwnershipAppTests` 14,
  and `MenuBarStateTests` 3. The seven new command cases verify availability/window
  refresh, auxiliary-window exclusion, actual configured fresh panels, the native File
  menu and empty key equivalent, bounded Unicode filenames, and spoken transitions.
- E4's App proxy data store is installed before controller construction. The unblocked
  live positive control uses the same factory for its data store and records the
  `.invalid` host. The written file is reopened without the export blocker; both export
  and standalone reopen issue zero HTTP(S) requests. PreviewKit's interceptor is unchanged.
- E8's existing 18-case matrix now forces `NSApp.appearance` to `.darkAqua` and restores
  the previous appearance afterwards, so resolved-system dark is exercised explicitly.
- ONE correctness-only opt-in smoke of each E9 probe body passed under the shared lock
  in Debug (3 tests, zero failures/skips): production export commits one sample each of
  `large-1mb.md` and `export-f-heavy.md` with 24 raster assets; the 64 MiB writer commits
  one sample; the typing body executes the native insertion and public-view update,
  then confirms the edit fences publication. All fixtures use canonical roots and
  anchored session bindings. No time/memory sample is reported as E9 evidence and the
  typing budget assertion is bypassed only by `PLAINSONG_EXPORT_E9_SMOKE=1`.
  Formal Debug/Release measurements remain **pending idle-machine run**.
- Reproduce the combined targeted run with `TEST_RUNNER_PLAINSONG_RUN_EXPORT_E9=1`
  and `TEST_RUNNER_PLAINSONG_EXPORT_E9_SMOKE=1` before
  `Scripts/run-export-html-hosted-tests.sh`, adding `-only-testing:PlainsongTests/MenuBarStateTests`,
  `-only-testing:PerformanceTests/ExportHTMLPerformanceTests`, and
  `-only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testTypingDuringActiveHTMLExportStaysWithinTheExistingFrameBudget`.
  Set `PLAINSONG_XCODEBUILD_LOCK` to the shared machine lock for coordinated runs.
  `Scripts/run-export-html-e9.sh --smoke Debug` also exposes the correctness-only mode;
  normal Debug/Release runs retain the idle check and existing typing assertion.
- `Scripts/check-export-sandbox-root.sh` passes: the production default root admits
  staging, nil root refuses, unauthorized outside publication is denied, and operation
  paths are absent. Locked `make build` passes; `git diff --check` passes.
  Pinned SwiftFormat 0.62.1 `make lint` exits 0 (312 warnings, zero serious).
  Changed feature files contain no session-specific lock/lint paths; no writer, bridge,
  preview source/bundle, dependency manifest or `project.yml` change is added by this review fix.
- Checked-box wording is narrowed to evidence: E7 covers native menu bounds and actual
  panel configuration/cancellation, while E9 covers declared identifiers, mapped labels,
  and the panel's native `save-panel` identifier (AppKit ignores the custom setter).
  Actual SwiftUI identifier delivery to NSMenuItem/banner controls, real sheet/Powerbox
  and bookmark-lifetime acceptance, keyboard navigation and VoiceOver remain owner work.
  Progress start, result and error post `announcementRequested` on the application;
  duplicate filename updates and silent cancellation do not announce again.
- Release test seams remain live, matching repository practice and the Release E9
  destination chooser. E6 owner boxes remain unchecked; no D5 relaxation or off-main
  writer change. The export-panel window-resign autosave exception is recorded under
  E7 and in the Phase B Decision Log; `agent.md` is unchanged. Main's Decision Log rows
  are untouched; only the feature's Phase A/Phase B rows are updated.

## 9. Performance and Security Acceptance

| Area | Rule |
|---|---|
| Measure first | Record Debug and Release samples for the production offscreen render, HTML serialization, PDF generation, and active-export typing latency before freezing export budgets. |
| Fixture shape | Include `Fixtures/large-1mb.md`, code/KaTeX/Mermaid-heavy content, MDX placeholders, and enough allowlisted raster assets to exercise repeated inlining. |
| Existing/new hard bounds | Per-image raster allowlist and ≤ 10 MiB cap, 32 MiB distinct decoded raster aggregate, 64 MiB final HTML UTF-8, path/symlink containment, user-SVG rejection, export CSP/URL-sink allowlist, no remote export fetch, and no new dependency are non-negotiable. |
| CI discipline | Deterministic correctness/security assertions are hard everywhere. Wall-clock numbers follow R15: hard locally and informational on hosted CI unless later evidence supports a stable hosted threshold. |
| Failure | Timeout, cancellation, stale render, resource-finalization failure, PDF error, or write uncertainty produces no claimed artifact and no visible-preview/source mutation. |

Do not invent or widen an export budget to rescue a failing run. Changing D3's aggregate
limits requires measured evidence plus an owner-approved Decision Log entry before
implementation ships.

## 10. Non-Goals

- No publish integrations.
- No custom export templates.
- No user CSS.
- No MDX component execution.
- No batch/workspace, selection-only, EPUB, or source-text PDF export.
- No alternative asset-folder/relative-path mode.
- No change to frontmatter rendering, preview sanitization, remote-image preference,
  workspace Save/Save Copy, or Experimental WYSIWYG promotion.

## 11. Sign-Off

| Role | Responsibility |
|---|---|
| Implementer | Keep all boxes unchecked until the owning PR carries the named evidence; stop at E0 failure; obey D1–D5 without silent fallback. |
| Owner | Explicitly sign off **D3 self-contained asset/style policy**, **D4 separate PDF/Print workflows**, and **D5 one-shot filesystem-authority exception** before PR B begins; run the Print-panel/product smoke in E5. |
| Maintainer | Review/squash-merge each PR after green required checks; never rely on the author to merge their own PR. |

### PR E2 review follow-up evidence — 2026-10-01

- `testFoundationScaffoldingIsReportedAfterTheReturnedDirectoryIsRemoved` covers absent,
  partly pre-existing, and fully pre-existing `.TemporaryItems/folders.<uid>` ancestors;
  `testFoundationScaffoldingIsReportedEvenWhenTheProviderThrows` and
  `testUnobservableFoundationScaffoldingBelowTheReturnedPathIsReported` cover acquisition
  failure and uncertain metadata. `testKnownAbsentScaffoldingThatBecomesUnobservableAfterProviderThrowsIsReported`
  distinguishes known absence from denied metadata; the outside-staging control
  `testUnobservableUnrelatedScaffoldingDoesNotRejectOutsideStaging` guards against rejecting
  every leaf grant when unrelated metadata is denied. Only the returned identity-checked empty
  directory is removed.
  `testPrivateRootMustExistBeforeStagingBegins` now reports the exact retained `Library` →
  `Data` ancestor chain when its provider creates a previously absent root.
- Root guards: `testPrivateRootObservationFailureLeavesOnlyRuleA` (stat failure),
  `testPrivateRootGetattrlistFailureRefusesRuleBWithoutPublication`,
  `testNonDirectoryPrivateRootRefusesRuleBBeforeGetattrlist`,
  `testPrivateRootTypeOrIdentityChangeBeforeGetattrlistRefusesRuleB`, and
  `testPrivateRootFirmlinkSpellingUsesKernelCanonicalContainment`, alongside the existing
  nil-root/symlink/containment controls. Injected input-shape testing is explicitly named
  `testExportAppPrivateRootValidatesInjectedContainerIDAndHomeSuffix`.
- Real app-sandbox process: run `Scripts/check-export-sandbox-root.sh`. It compiles the same
  production `AppState.exportAppPrivateRoot()` source into a helper signed with Plainsong's
  sandbox entitlements, without injecting its environment or home. On macOS 27 / Xcode 27:
  `APP_SANDBOX_CONTAINER_ID=app.plainsong.export-root-probe`; `NSHomeDirectory()` was
  `/Users/davis._.su/Library/Containers/app.plainsong.export-root-probe/Data`; default root was
  that non-nil Data directory. The helper's unique `/private/tmp` write was denied and absent.
  With the actual root, production writer + Foundation provider reached one root canonical
  observation, one staged-file create and one publication attempt for a unique leaf in the real
  user's home. Publication was correctly denied with `EPERM` because no Powerbox grant was
  supplied; cleanup proved the staged file/directory absent. A nil-root control refused at
  containment with zero staged creates/publications. This proves runtime acquisition and rule
  (b) supply, **not** a successful `NSSavePanel` grant. PR F's save-panel owner smoke for
  `~/x.html`, accented folders and an external APFS root remains open. The scaffolding tests
  simulate Foundation's observed external-root layout; no external volume was written here.


### Handoff 22 E9 admission — 2026-10-04

Formal E9 remains **pending idle-machine run**. Debug and Release both exited 75
at 1-minute load 8.15 (>1.0); zero samples, zero new E9 boxes checked. Candidate SHA,
raw logs, JSON and rerun commands are in `docs/perf-log.md`, section
"Export F E9 idle admission — 2026-10-04". Three qualified runs per configuration
are still required. Keyboard/VoiceOver acceptance remains owner-only.


### Handoff 22 E9 retry after handoff 23 — 2026-10-04

Formal E9 remains **pending idle-machine run**. On the post-23 retry, Debug and
Release refused 1-minute loads 4.67 and 5.34 (require ≤1.0), both exit 75; no
xcodebuild or performance probe ran. Candidate SHA, raw logs, JSON and commands
are in `docs/perf-log.md`, "Export F E9 retry after handoff 23 — 2026-10-04".
Zero qualified runs and no new E9 boxes; ≥3 Debug and ≥3 Release runs still
required. Keyboard/VoiceOver remains owner-only.


### Handoff 22 E9 third idle admission attempt - 2026-10-04

E9 remains **pending idle-machine run**. Debug/Release refused loads 15.23/14.00
(require <=1.0), each exit 75, zero samples or new E9 boxes. See perf-log's third
idle admission section and `docs/evidence/handoff22-pr138-20261004-retry3.json`
for candidate SHA, raw logs and exact rerun commands. Three qualified runs per
configuration and owner keyboard/VoiceOver acceptance remain open.


### Handoff 22 E9 fourth idle admission attempt - 2026-10-04

E9 remains **pending idle-machine run**. Debug and Release refused load 4.10
(require <=1.0), each exit 75; zero samples or new E9 boxes. See the fourth
idle admission section in `docs/perf-log.md` and
`docs/evidence/handoff22-pr138-20261004-retry4.json`. Three qualified runs per configuration
and owner-only keyboard/VoiceOver acceptance remain pending.


### Current Handoff 22 E9 recorded-load evidence - 2026-10-04

The measuring-and-recording bullet is now proven by ten Debug and ten testable-Release
runs of `ExportHTMLPerformanceTests.testProductionOffscreenExportTimeAndHostMemory`,
covering large-1mb.md, the code/KaTeX/Mermaid heavy fixture and 24 distinct bounded
raster assets. Median/range wall time and sampled host RSS are recorded in
`docs/perf-log.md`, "Current Export F E9 recorded-load results", with full samples at
`docs/evidence/handoff22-pr138-20261004-paired-final.json`.

The paired no-export/active-export typing probes and the named 64 MiB writer test
also ran ten times/configuration. The specified relative-regression rule detects
no signal; Debug CI is wide and 3/10 export typing values exceed 16 ms. Writer maxima
are Debug 49.577 ms and Release 24.767 ms, so the hundreds-of-ms trigger is not met.
These are observed under recorded load; no budgets are frozen. The absolute typing
budget bullet stays unchecked. Keyboard/VoiceOver, physical input, Powerbox/iCloud
and full-suite regression acceptance stay open. Product/writer code is unchanged.

### PR G design stop — 2026-10-04

`ExportPDFPaginationDesignStopTests.testFixedHeightCaptureDropsHorizontallyClippedTableContentAfterReadyBarrier`
reuses E0 capture helpers after the exact render and D2 barrier on F's blocked
offscreen controller. A 12-column table plus E0's tall fixture yields 3 valid pages
at 14,354 pt: all 420 vertical sentinels survive once/in order, but columns 04–11
are missing. Table scroll width is 2,299 pt inside a 732-pt scroll container;
document width remains 800 pt. A diagnostic expansion control captures all columns.
This reproduces the required wide-table design stop; it does not revoke E0's
accepted fixture result or establish impossibility for a future layout policy.

Eight hosted tests pass (7 E0, 1 diagnostic), with no failures/skips. The diagnostic
asserts the limitation and closes no gate. Product PDF/Print implementation, E5,
remaining E4/E6–E9 automation, real panel/Powerbox/keyboard/VoiceOver, and PDF/Print
E9 (**pending idle-machine run**) remain open. See
[the evidence and reproduction](export-pdf-print-design-stop.md) and
[the unchecked owner checklist](export-pdf-print-checklist.md).

### PR G — 2026-10-06

Export as PDF… is panel-first, like HTML, and writes `.pdf` through `writeExportArtifact`
with `kind: .pdf`. Print… renders on the same offscreen controller and then prints the
captured PDF through `PDFDocument.printOperation` and the standard panel (B1; the
originally sketched `printOperation(with:)` + horizontal fit is superseded by the D4
amendment). No bridge change. `ExportPDFPagePlanner` now implements the A1
variable-height plan; `fixedHeight` is retired. The 2026-10-04 diagnostic remains: an
unexpanded capture still clips wide-table columns. Product capture expands overflow
first.

PDF/Print E9 timing is **pending idle-machine run**.

### PR G A1/B1 implementation — 2026-10-07

- Mechanism: `ExportPDFMeasurement` injects the export-only overflow style, settles
  full-size geometry (no width ceiling), and measures every unsplittable span —
  atomic boxes and text line boxes — plus fixed/sticky/transformed/floated offenders.
  `ExportPDFPagePlanner.plan` splits at safe breaks within the width-adjusted capture
  area hard budget and the paper imageable aspect soft budget for Print; the old
  `14,400 / scale` rule is superseded. An unbreakable run taller than the budget throws
  `oversizeAtomicBox`, and a break crossing an offender throws
  `break-crosses-positioned-content`. `ExportPDFPageJoiner` concatenates the per-page
  `pdf(configuration:)` captures, scaling media boxes and drawing by `uniformScale`
  in PDF space when the contained width exceeds 14,400 pt (superseded by the
  per-page `pageScale` of the 2026-10-08 owner decision below).
- Print (B1): the same snapshot renders light, the planner bounds pages by the
  imageable aspect, and `PDFDocument.printOperation(.pageScaleToFit)` runs the real
  standard panel. `com.apple.security.print` is required — without it the sandboxed
  app sees no CUPS destinations and `runModal` raises the system no-printers alert.
  File › Print… replaces the system `.printItem` group on ⌘P; Page Setup… is dropped.
- Lifecycle: the print-sheet host window blocks every export command while up; a
  supersede or cancel ends the sheet and resolves the awaiting task exactly once;
  `ExportPrintCompletion` is registry-retained until `didRun` because
  `NSPrintOperation` does not retain its delegate. `checkExportAlive` runs between
  every WebKit await so a mid-capture WebContent teardown fails typed.
- Feedback: `ExportHTMLStopReason.captureFailed(ExportPDFCaptureError)` maps each
  case to an actionable notice; `oversizeAtomicBox` names the 200-inch limit. A
  completed print posts no banner.
- Verification on this worktree (macOS 27.0 26A428, Debug, Xcode beta): PreviewKit 87,
  MarkdownCore 320, EditorKit 445 (7 skips), zero failures; locked `make build`
  passes. Hosted matrix under `PLAINSONG_XCODEBUILD_LOCK` with a fresh loopback
  recorder: 97 tests, 1 expected opt-in skip, zero failures — covering
  `ExportPDFAcceptanceAppTests`, `ExportPDFCommandAppTests`, `ExportPDFLayoutAppTests`,
  `ExportPDFMatrixAppTests`, `ExportPDFMechanismSpikeTests`, `ExportPDFOfflineTests`,
  `ExportPDFPaginationDesignStopTests`, `ExportPrintSheetAppTests`,
  `ExportHTMLCommandAppTests`, `ExportHTMLFeedbackAppTests`, `ExportHTMLOfflineTests`,
  `ExportDestinationOwnershipAppTests`, `MenuBarStateTests`, and
  `PlainsongMenuKeyBindingTests`; the ExportPDF* set was run a second time green.
  Result bundles: `/private/tmp/plainsong-export-g-20a-run4.xcresult` (clean full
  matrix), `/private/tmp/plainsong-export-g-20a-run3.xcresult` (ExportPDF* stability
  rerun; its only failure is `ExportHTMLOfflineTests` tripping its strict
  empty-recorder assert on a recorder reused from the prior run — it passed against a
  fresh recorder in both full runs), `/private/tmp/plainsong-export-g-20a-print.xcresult`
  (real-sheet isolation run), and `/private/tmp/plainsong-export-g-20a-1mb.xcresult`
  (opt-in `large-1mb.md`). The real print job artifact is
  `/private/tmp/plainsong-export-g-20a-print-job.pdf`.
- A1 acceptance per fixture (pages / max page height / scale / capture time under
  recorded load): see `docs/perf-log.md`. `large-1mb.md` stays opt-in.
- Environment note: the hosted real-print path needs a configured CUPS destination
  inside the sandbox; the sheet tests skip with a reason when
  `NSPrinter.printerNames` is empty. Since 2026-10-08 they are additionally opt-in —
  `TEST_RUNNER_PLAINSONG_REAL_PRINT=1` is required, so they do not run in the default
  matrix. The offline tests need the external loopback
  recorder (`TEST_RUNNER_PLAINSONG_EXPORT_TEST_PROXY_PORT`); reusing a recorder
  across `xcodebuild` invocations breaks `ExportHTMLOfflineTests`'s strict
  empty-recorder assert, so each run gets a fresh proxy.
- Still open: real NSSavePanel/print-panel owner smoke, Powerbox/iCloud, keyboard-only
  and VoiceOver acceptance, PDF/Print E9 (**pending idle-machine run**), and the
  E5 finalized-images/highlighted-code assertions.
### PR G per-page width/scale implementation — 2026-10-08

- Mechanism: the measurement script also returns the settled `#preview-root`
  baseline width and a `wide` list of overflow right edges (minY, maxY, maxX —
  the edge plus root right padding). `ExportPDFPagePlanner.plan` computes each
  page's own width as the widest edge intersecting its span, clamped to
  [baseline, contentWidth]; at this step `hard(W) = 14,400 / pageScale(W)` —
  superseded 2026-10-09 by the flat `maximumSide` plus the 2²⁹ px
  `captureAreaBudget`, because a budget that grows with W let a very wide page's
  capture terminate WebContent — and, for Print,
  `soft(W) = min(hard, W × aspect)`. The greedy fixed point grows W only through
  the finite set {baseline} ∪ {ceil maxX} ∪ {contentWidth}, so it terminates;
  each emitted page is contiguous, covers [0, contentHeight] with no empty page,
  contains every right edge in its span, and respects the hard cap — plus the
  soft aspect budget unless it extends to the end of an atomic run. A break
  crossing positioned content throws `breakCrossesPositionedContent`.
- Joiner/document: `ExportPDFPageJoiner.join(pieces:scales:)` scales each
  piece's media box and drawing CTM by its own factor (mismatched counts throw);
  `ExportPDFDocument` exposes `pageScales`, `pageWidths`, `minimumScale`, and
  `shrunkPages`. A PDF with shrunk pages still commits, then posts the
  `exportedWithShrunkPages` warning naming up to three pages and the smallest
  percentage. Print shows no warning.
- Print: `exportPrintPageAspect` reads the orientation-aware imageable bounds
  with no manual inversion, so landscape `NSPrintInfo` yields a landscape
  aspect; the soft budget extends a page to the end of a tall atomic run (a tall
  image or Mermaid diagram) instead of throwing. The run's `operation.printInfo`
  copy persists to the next Print on success only. `printDocumentObserver`
  exposes the captured `PDFDocument` for hosted content assertions.
- Verification: see the locked hosted runs recorded with this change
  (PreviewKit `swift test`, the ExportPDF*/ExportPrint*/ExportHTML*/
  ExportDestination* matrix — ExportPDF* twice — `make build`, pinned lint).
  Result bundle paths are recorded in `docs/perf-log.md` and the PR notes.
- Still open: real NSSavePanel/print-panel owner smoke, Powerbox/iCloud,
  keyboard-only and VoiceOver acceptance, PDF/Print E9 (**pending idle-machine
  run**), and the E5 finalized-images/highlighted-code assertions.

### PR G wide-run isolation + capture-area cap — 2026-10-09

- **E1 wide runs.** An extent whose right edge crosses the product's wide
  threshold — `maximumSide` (14,400 pt) for PDF, `baseline / printWideFraction`
  (`printWideFraction = 0.9`, ≈1.11 × baseline) for Print — joins a *wide run*:
  the union of the wide extents' vertical spans, merged on overlap or touch,
  snapped outward to merged-unsplittable-interval edges so every boundary is a
  safe break, clamped to the document, and merged again. Run tops and bottoms
  are mandatory breaks: a page may end there but never crosses, so prose never
  shares a page with wide content. Inside a run the per-page width growth and
  soft Print aspect extension are unchanged; outside, nothing is scaled.
- **Capture-area cap.** The probe observed WebContent termination near a single
  `WKWebView.pdf` raster of 2³⁰ px (measured 2026-10-09, `docs/perf-log.md`); it
  did not establish the underlying failure mechanism. `captureAreaBudget` targets
  2²⁹ px (~2× margin); `hardBudget(width)`
  keeps the flat 14,400 CSS pt cap until a page's own width would exceed the
  raster budget, then trades height for width. An unbreakable interval taller
  than the width-adjusted budget throws `oversizeAtomicBox` (CSS height).
- **One planned page = one PDF page.** Each `pdf(configuration:)` piece is
  parsed via `CGPDFDocument`; ≠ 1 page throws typed
  `ExportPDFCaptureError.pageCountMismatch(planned:captured:)`, as does a
  joined total ≠ the plan. An unplanned WebKit split now fails instead of
  silently mis-splitting.
- **B2 content height.** The settled height is measured from actual content
  (root in-flow descendants' max bottom + root bottom padding/border), never
  `clientHeight`; `#preview-root { min-height: 0 !important }` is added to the
  export-only `plainsong-export-layout` style so `100vh` no longer inflates
  measured height. A trailing planned page intersecting no measured span is
  dropped as a safety net (a span-free document keeps its budget-split tail —
  blankness is unprovable there).
- **M2 Print persistence.** The next `lastPrintInfo` is a fresh
  `NSPrintInfo.shared.copy()` carrying only paper name, paper size,
  orientation, and printer from a *completed* run's `printInfo`; a cancelled
  or failed run changes nothing. Plainsong still performs no printer or system
  mutation — the standard panel owns all printing UI.
- **Tests.** Planner: `ExportPDFPagePlannerRunTests`,
  `ExportPDFPagePlannerPrintRunTests` (run isolation, boundary snapping,
  strict thresholds, area-cap oversize, randomized invariants). Hosted PDF:
  `ExportPDFWideRunsAppTests` (minified `text` fence, very-wide and mid-width
  tables, wide code, quote/list/table — every page count equals plan, no blank
  tail, baseline measured from the root border edge). Hosted Print:
  `ExportPrintWideRunsAppTests` (A4 portrait/landscape isolation, no blank
  sheets, kitchen-sink sheet count), plus persistence/job-settings cases in
  `ExportPrintPaginationAppTests`.
- **Verification (macOS 27.0, Xcode 27.0 beta, Debug, shared lock):**
  PreviewKit `swift test` 116/116, MarkdownCore 320/320; hosted export matrix
  45 tests (5 expected opt-in skips) + ExportDestination/ExportHTML
  52 tests, zero failures; `make build` passes; pinned SwiftFormat 0.62.1
  lint clean (0 serious). Fixture-level metrics are in `docs/perf-log.md`.
- Still open: real NSSavePanel/print-panel owner smoke, Powerbox/iCloud,
  keyboard-only and VoiceOver acceptance, PDF/Print E9 (**pending idle-machine
  run**), and the E5 finalized-images/highlighted-code assertions.

### PR L preview stylesheet note (2026-10-08)

The preview’s Apple system palette replaces highlight.js `github.css`; dark function,
link and comment colors are adjusted for at least 4.5:1 on `#2a2a2c`. Because export
captures the bundled preview stylesheet, this also changes embedded HTML export CSS and
rendered PDF CSS. ExportHTML/ExportPDF hosted regression tests must rerun with the
regenerated bundle; this change does not close owner PDF/Print or performance gates.


### PR G DOM layout-width floor repair — 2026-10-15

- PR #147 head `259f3c378ed8f18645a2b2cf6800af711de79699` failed CI run
  `38601864817` on macOS 15.7.9: 28 hosted PDF/Print cases failed, primarily
  after the 10-second `geometryUnstable` timeout. The settle loop floored only
  the native frame width, then compared that frame against the raw DOM width;
  a stable DOM narrower than the floor could never satisfy the equality check.
  The failed log does not expose per-iteration widths, so the precise WebKit
  frame-propagation mechanism remains unproven.
- `settleExportGeometry` now applies the invocation's layout width as an
  important `min-width` on the dedicated export document's `html` element
  before measuring. This establishes the containing block in WebContent and
  preserves the existing root maximum, overflow growth, content-height measure,
  and geometry-stability check. PDF and Print share this setup.
- Deterministic regression:
  `ExportPDFWideRunsAppTests.testExportGeometryEstablishesTheLayoutFloorInTheDOM`
  forces a zero-width HTML containing block while the native view is 800 pt.
  Before the fix, the root measured 68 pt and the extracted PDF heading split
  across lines. After the fix, the root reaches the layout width, the complete
  heading and both ordered sentinels survive, and the PDF is one unscaled page.
  `ExportPDFLayoutAppTests.testExportOverflowStyleDoesNotChangeAnotherController`
  also asserts that a live controller receives no minimum-width override.
- Local red/green evidence (macOS 27.0, shared Xcode lock):
  `/private/tmp/pr147-geometry-red.xcresult` executed the new regression with two
  expected assertion failures; `/private/tmp/pr147-geometry-green.xcresult`
  executed the regression and live-preview isolation case, 2 tests, 0 failures.
  These local results do not establish macOS 15 acceptance; that requires CI
  on the updated PR head.
- The first full local run also exposed an independent positive-control race in
  `ExportNetworkInterceptorTests`: the recorder publishes an accepted connection
  before receiving its request line. The old nonempty wait could finish on that
  placeholder, fail the hostname assertion, and then print a completed CONNECT
  request in its diagnostic. A localhost-only probe reproduced both states
  (`/private/tmp/pr147-recorder-race.log`). The positive control now waits for
  the expected hostname and checks one recorded snapshot. Negative zero-network
  checks still count an accepted connection immediately; their strictness and
  the existing 20-second deadline are unchanged.
- Owner panel/Powerbox/iCloud, keyboard/VoiceOver, E5's remaining content
  assertions, and idle-machine E9 gates retain their existing status.

### E9 typing isolation probe — 2026-11-18

The bullet "Export work never enters the editor keystroke path; the existing < 16 ms
typing budget remains green while export is active" stays **unchecked**. A new probe,
`AppBackedEditorPerformanceTests/testTypingStaysIsolatedFromActiveHTMLAndPDFExport`
(`Scripts/run-export-html-e9.sh --typing Release|Debug`), interleaves 16 rounds of typing
with and without an active Export as HTML… or Export as PDF… of `large-1mb.md` in one
process, compares keystrokes within burst-position strata after the same idle time, and
records the export's main-thread work with no typing. Method, criteria fixed before the
run, superseded runs, and results: `docs/perf/2026-11-18-export-e9-typing-isolation.md`.

- No keystroke during an export changed the export's operation or task, and all 64
  fenced exports stopped with `.documentChanged` and wrote nothing.
- Typing during an export is not slower, for either product, in Release or Debug.
- Release HTML passes every criterion. Release PDF fails one: the first keystroke of a
  burst during the export has p95 31.8 ms. The no-export burst after the same idle time
  fails it the same way: with no export, the first keystroke after about a second of
  idle has a median of 20–33 ms. That cost is a §12 finding of its own; the §12 hosted
  test, which types after 100 ms, cannot see it.
- The export does up to 67 ms of main-thread CPU in one slice about 1 s in (Release), and
  41–85 ms wall at the command; no Release slice reaches 100 ms. A keystroke due during
  one waits for it. A Release replication with a corrected busy-slice monitor gives the
  same verdicts.

Open for the owner: whether the no-export control answers the PDF first-keystroke
criterion or the after-idle cost must be fixed first, and whether those main-thread
chunks are acceptable. Both were decided on 2026-11-28 (next section).

### E9 typing isolation owner acceptance — 2026-11-28

A testable Release re-run of the probe on `main` at `15ec386f`, which includes #279,
reproduced the 2026-11-18 verdicts. HTML passed G0, G1 and G2. PDF passed G0 and G1
and failed G2's first-keystroke clause. Its worst first keystroke took 30.87 ms during
export and 13.92 ms in the same round without export. First-keystroke medians without
export were 13–14 ms after 1.1–1.6 s of idle and 17–28 ms after about 2–27 s. See
`docs/perf/2026-11-28-export-e9-typing-rerun.md`.

The owner closed E9 with the PDF G2 exception and accepted the main-thread work
during export. The longest PDF warm-export slice took 222.4 ms elapsed and 73.4 ms
of main-thread CPU. The longest scheduled keystroke wait in the PDF typing rounds
was 182.7 ms. First-keystroke latency after idle remains open under §12. See
`docs/decisions/2026-11-28-export-e9-typing-owner-acceptance.md`.
