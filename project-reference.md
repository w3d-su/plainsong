# Project reference

Sections 1–17 govern changes wherever their requirements apply. Section 17 sets the collaboration rules for implementation work. Dated milestones and completed handoffs record what happened at that revision. The [root instructions](AGENTS.md) supersede the original blanket requirement to read this entire file before every task. The [release performance gates](docs/release-performance.md) define the current measurements and the per-PR typing-regression veto. The text below began as `agent.md` and is maintained in this file. A behavior change updates its section here in the same commit (§17.13).

# agent.md — Plainsong (Native macOS Markdown/MDX Editor)

> **Read this file fully before writing any code.** It is the single source of truth for
> architecture, conventions, and roadmap. If you (an LLM agent or human) make a decision
> that contradicts or extends this document, add a **Decision Log** entry (a new file in
> `docs/decisions/`, §18) in the same commit.

---

## 1. Project Overview

**Plainsong** is a native macOS Markdown editor written in Swift, in the spirit of Typora,
optimized for blog authoring workflows (`.md` and `.mdx` files, YAML frontmatter, folder-based
projects such as Astro/Next.js content directories).

### Goals

- Native macOS app (Swift + SwiftUI shell + AppKit text engine). No Electron, no Catalyst.
- First-class editing of `.md`, `.markdown`, `.mdx` files.
- Live preview rendered side-by-side with synchronized scrolling (Phase 1), evolving into
  Typora-style in-place WYSIWYG rendering (Phase 2, see §13).
- Syntax highlighting in the editor (markdown structure + embedded code blocks + JSX in MDX).
- Context-aware autocompletion (snippets, link paths, fence languages, frontmatter keys).
- Open a single file *or* a folder workspace with a file-tree sidebar.
- Fast: instant typing latency on documents up to ~1 MB; preview updates < 150 ms debounced.

### Non-Goals (for now)

- iOS/iPadOS UI is outside the macOS roadmap. The separately authorized iOS/iPadOS 26+
  source-editor and preview work follows [`docs/ios/README.md`](docs/ios/README.md):
  12 parallel implementation lanes and one integration owner, frozen C0 interfaces,
  isolated worktrees, and M0 real-device gates before production composition.
  C0 supplies compile-time contracts and an unavailable app scaffold. Production
  providers, device validation, persistence, performance and IPA installation remain
  separate gates in `docs/ios/integration-ledger.md`.
- Cloud sync, accounts, collaboration.
- Full MDX component *execution* with user project bundling (placeholder rendering instead; see §9).
- Plugin system for third parties.

### Locked Product Decisions

| Decision | Choice |
|---|---|
| Editing model | Phase 1: two-pane source + live preview. Phase 2: Typora-style WYSIWYG. |
| File handling | Both single-file open and folder workspace with sidebar. |
| Preview technology | Native AppKit/TextKit 2 editor + `WKWebView` preview running a local JS pipeline. |
| Documentation language | English (this file). |
| Min deployment target | macOS 14 (Sonoma). |
| UI framework | SwiftUI app shell; AppKit (`NSViewRepresentable`) for the text editor. |
| License | GPL-3.0-or-later, because the macOS editor links STTextView under GPLv3 (`docs/decisions/2026-11-06-gpl-3.0-or-later-license.md`). |

---

## 2. Tech Stack

| Layer | Technology | Notes |
|---|---|---|
| Language | Swift 6 | Swift 6 language mode is the default for the app project and first-party Swift packages; dependencies select their own language modes. |
| UI shell | SwiftUI (windows, sidebar, settings, toolbars) | |
| Text editor | [STTextView](https://github.com/krzyzanowskim/STTextView) (TextKit 2, AppKit) wrapped in `NSViewRepresentable` | Actively maintained; provides plugins and the completion window (line numbers are EditorKit's own, §6.1). Keep it behind our own `MarkdownEditorView` abstraction so it can be swapped for raw `NSTextView`+TextKit 2 if needed. |
| Syntax highlighting | [SwiftTreeSitter](https://github.com/tree-sitter/swift-tree-sitter) behind the EditorKit `MarkdownSyntaxHighlighter` façade | Async, visible-range highlighting; Neon adoption is deferred until its dependency graph is deterministic (§18). |
| Grammars | `tree-sitter-markdown` (block) + `tree-sitter-markdown-inline`, with injections: yaml (frontmatter), html, tsx (MDX/JSX regions), plus common fence languages (swift, js, ts, tsx, python, bash, json, css, html, yaml, go, rust) | Grammars vendored as SPM targets (each grammar repo ships an SPM package, or we wrap the C source). |
| Structure parsing (outline, etc.) | Reuse the tree-sitter syntax tree. Optionally [swift-markdown](https://github.com/swiftlang/swift-markdown) for export tasks. | Avoid two parsers driving the same UI. |
| Preview | `WKWebView` + local JS bundle built with **esbuild** from `preview-src/` | No remote network access by default (strict CSP). |
| Preview JS pipeline | unified: `remark-parse`, `remark-gfm`, `remark-frontmatter`, `remark-math`, `remark-mdx` (mdx only) → `rehype`, `rehype-katex`, `highlight.js` for fences; `mermaid` for ```mermaid fences; `morphdom` for incremental DOM patching | unified/remark is the standard 2026 pipeline and the only realistic path to MDX support. |
| Persistence of prefs | `UserDefaults` + built-in and imported editor color themes; user CSS deferred | |
| Project generation | **XcodeGen** (`project.yml` committed; `.xcodeproj` is generated, never hand-edited) | pbxproj diffs are hostile to LLM collaboration. |
| Lint/format | SwiftFormat + SwiftLint (configs committed) | |
| Updates | [Sparkle](https://github.com/sparkle-project/Sparkle) 2.10.0, App target only | Pinned to revision `eef1a539a373c1f1a320624b1130fc5de7b2e100` (tag 2.10.0). `PLAINSONG_UPDATES_ENABLED` defaults to NO, so a development or test build does not create or start `SPUUpdater` and makes no update request. `Scripts/release.sh` builds with YES; the feed URL, public EdDSA key and signed-feed keys are in every build's Info.plist. With YES the updater starts only after the first workspace window attaches, because Sparkle's second-launch prompt shown earlier kept SwiftUI from opening the launch window. Packages must not import Sparkle. |
| JS tooling | Node 20+, npm, esbuild, vitest (preview pipeline unit tests) | |

**Dependency policy:** keep the dependency list short. Adding any new Swift package or npm
package requires a `docs/decisions/` entry explaining why, and its license must be
compatible with GPL-3.0-or-later. `docs/decision-log.md` is the archive and does not take
new rows.

---

## 3. Repository Layout

```
blogeditor/
├── agent.md                  # ← this file
├── project.yml               # XcodeGen manifest (source of truth for the Xcode project)
├── Makefile                  # bootstrap / generate / build / test / preview-bundle
├── App/                      # Thin app target (SwiftUI)
│   ├── PlainsongApp.swift   # @main, WindowGroup, Settings scene
│   ├── AppState.swift        # one façade per workspace window: WindowState + WorkspaceRootContext, sharing AppDocumentRegistry; KeyWindowRouter picks the key façade
│   ├── Views/                # SwiftUI views: WorkspaceWindow (split view), WorkspaceSidebar, WorkspaceDetail, DocumentJumpBar, WorkspaceInspector, WorkspaceToolbar, WorkspaceStatusBar
│   └── Resources/            # Assets, preview dist bundle (generated), themes
├── AppIOS/                   # iOS/iPadOS app target (`docs/ios/README.md`)
├── Packages/
│   ├── MarkdownCore/         # Pure logic: document model, markdown utilities, completion engine, scroll-sync mapping. No AppKit/SwiftUI imports. Testable via `swift test`.
│   ├── EditorKit/            # STTextView wrapper, tree-sitter highlighting, editing behaviors (AppKit)
│   ├── PreviewKit/           # WKWebView controller, JS bridge, asset URL scheme handler
│   ├── WorkspaceKit/         # File tree model, FS watching, security-scoped bookmarks, atomic save
│   ├── SyntaxKit/            # tree-sitter parsing shared by EditorKit and EditorKitIOS; vendored TSX and YAML grammars
│   ├── WorkspaceCore/        # Portable workspace tree and path logic shared by WorkspaceKit and WorkspaceKitIOS
│   ├── EditorKitIOS/         # iOS source editor (UIKit)
│   └── WorkspaceKitIOS/      # iOS document access, recovery, and workspace (Files/iCloud)
├── AppTests/                 # Hosted app tests (`PlainsongTests`)
├── PerformanceTests/         # §12 budget tests
├── PlainsongUITests/         # XCUITest smoke
├── AppIOSTests/              # iOS app tests (`PlainsongIOSTests`)
├── IOSAcceptanceTests/       # iOS acceptance UI tests and pinned resources
├── Fixtures/                 # Shared Markdown/MDX fixtures (§16)
├── Scripts/                  # Release, sandbox-probe, lint-guard, and iOS tooling
├── Prototypes/iOSM0/         # iOS M0 device-gate prototype
├── docs/                     # Gate documents, `decisions/`, `perf/`, retained evidence
├── preview-src/              # JS/TS source for the preview pipeline (npm workspace)
│   ├── package.json
│   ├── src/index.ts          # bridge protocol impl, render(), morphdom patching, scroll sync
│   ├── src/pipeline.ts       # unified pipeline (md and mdx variants)
│   ├── src/styles/           # preview CSS (Apple system palette, Xcode-style syntax colors)
│   └── test/                 # vitest specs
└── .github/workflows/ci.yml  # preview, lint, package workspace, appcast, one hosted build and four XCTest shards; docs-only pushes and PRs run `changes` and `build-and-test`
```

Build artifacts: `preview-src` builds to `App/Resources/preview/` (`index.html`, `bundle.js`,
`mermaid.js`, `bundle.css`, woff2 KaTeX `fonts/`). The dist output **is committed** so Swift-only agents can build the app without
Node installed; regenerate with `make preview-bundle` whenever `preview-src/` changes.

Manual Swift linker harnesses must include the approved portable package dependencies:
`WorkspaceKit` requires `WorkspaceCore`, while the parser extraction belongs to
`SyntaxKit`. Keep missing-object refusals and existing sandbox assertions. For iOS
package test admission, verify an enabled test plan, built test bundle and actual
named results; a library-only `build-for-testing` does not verify test compilation.
Current iOS runtime/provider/device gates are recorded in `docs/ios/integration-ledger.md`.


---

## 4. Architecture

```
┌────────────────────────── SwiftUI App Shell ──────────────────────────┐
│  WorkspaceWindow                                                      │
│  ┌──────────┐  ┌─────────────────────────┐  ┌──────────────────────┐  │
│  │ Sidebar  │  │  EditorPane (AppKit)    │  │  PreviewPane         │  │
│  │ FileTree │  │  STTextView + TreeSitter│  │  WKWebView + bridge  │  │
│  └────┬─────┘  └───────────┬─────────────┘  └──────────┬───────────┘  │
│       │                    │                           │              │
│  WorkspaceKit         EditorKit                   PreviewKit          │
│       └────────────┬───────┴───────────────┬──────────┘               │
│                    ▼                       ▼                          │
│              MarkdownCore (document model, completion, sync map)      │
└───────────────────────────────────────────────────────────────────────┘
```

### Data flow (Phase 1)

1. `DocumentSession` (MarkdownCore) owns the canonical text (`String` + version counter)
   for one open file.
2. Editor edits → `DocumentSession.apply(edit)` → publishes change (Combine/AsyncStream).
3. `MarkdownHighlightService` receives edits → tree-sitter re-parse → highlight attributes
   applied asynchronously to visible range.
4. A debounced (150 ms) subscriber sends `{text, version, fileKind, baseURL}` to the
   preview via the JS bridge. JS renders HTML, patches DOM with morphdom, reports back
   `renderComplete(version)`.
5. Scroll sync uses line ↔ DOM node mapping (§8).
6. Autosave: debounced 1 s after last edit + on window resign. `KeyWindowRouter` flushes
   the façade that resigned. The flush itself is app-global: it saves every connected
   window's document, warm session and retired session that may autosave. Writes use
   `Data.write(.atomic)`. The file watcher suppresses self-triggered events by comparing
   content hash.

### Key types (initial sketch — keep names)

- `DocumentSession` — open file: text, version, undo coordination, dirty state, encoding.
- `Workspace` — root folder URL, file tree snapshot, watcher, bookmark data.
- `EditorController` (EditorKit) — owns STTextView, applies behaviors, exposes
  `onTextChange`, `onSelectionChange`, `visibleLineRange`.
- `PreviewController` (PreviewKit) — owns WKWebView, queues render requests, drops stale
  versions, handles bridge messages.
- `CompletionEngine` (MarkdownCore) — pure function: `(text, cursorOffset, context) -> [Completion]`.
- `SyncMap` (MarkdownCore) — source line → preview anchor id mapping helpers.
- `WindowState` (App) — one window's document, layout, navigation, Find host, sidebar tree
  and search, completion metadata, prompts, errors, and export bookkeeping.
- `WorkspaceRootContext` (App) — one workspace root's scan snapshot, authority, generation,
  security scope, watcher, deferred refresh, and image-placement fence.
- `AppDocumentRegistry` (App) — per-file and app-global state that the cross-window
  invariants (`docs/window-state-gates.md` §3.4) must see: writers, bindings, external-change
  state, quarantine, session cache and LRU, recovery stores, notices, recents, preferences,
  services, and the one Replace authority generation. Its `sessions(from:)` enumerator over
  every connected window (`AppState.connect(_:)`), the warm cache, and the documented extras
  is the only session inventory, and only the registry touches the warm cache (§3.4 I2).
  `AppState` forwards the containers' remaining properties under the old names. It re-sends the
  containers' own changes, but of the shown session only the file URL and kind: a view that
  shows dirty state, word counts or workspace search state observes the `DocumentSession` or the
  `WorkspaceSearchStore` itself
  (`docs/decisions/2026-12-23-publish-typing-changes-only-where-they-show.md`).
  `KeyWindowRouter` (App) maps each workspace window to its façade. Menus, Find, and the
  Carbon ⇧⌘F hot key ask it for the key façade when the command runs. A key sheet or
  child window resolves to its workspace window; any other key non-workspace window has
  no target, so commands do not fall back to a main window.

### Concurrency rules

- UI mutation on `@MainActor` only.
- When another window has advanced a document, the editor can publish a stale edit only if
  the retained UTF-16 offsets are unique within the reconciliation budget and the edits are
  compatible. Current-revision publications take the direct path.
  [Source reconciliation decision](docs/decisions/2026-12-06-source-reconciliation.md)
- tree-sitter parsing and highlight query execution off main thread (`MarkdownHighlightService`
  handles this; do not block it).
- Preview render requests are single-flight: one render is in JavaScript at a time and the
  newest request replaces the pending one, sent when the in-flight render posts
  `renderComplete` or after a 2 s watchdog (a throwing md pipeline or a stale-dropped render
  posts nothing). Stale `renderComplete` responses still free the slot but are otherwise
  ignored. A session render whose (session, version, file, presented document, asset root,
  theme, remote-image policy, line breaks) equals the last submission is dropped as a
  duplicate. A queued render reads the last three when it is sent, and the submission
  records the values it was sent with, so the key always names what the DOM shows.
- Editor highlight requests restart through `EditorHighlightScheduler`: each request cancels
  the executing request and replaces the pending revision in the caller's turn. One runner
  waits for cancelled work to return before starting the latest request, so at most one
  highlight parse executes, with bounded pending work. The 20 ms debounce starts before
  waiting for cancelled parsing. Do not drive them with SwiftUI `.task(id:)`, which was
  observed to drop the final request of a burst (Decision Log 2026-10-01).
  The binding setter still schedules the edit immediately. With a visible range and inline
  fold reveal off, one SwiftUI observation of the same binding and shared UTF-8 buffer can
  reuse that pending request until parsing starts. Inactive requests never suppress an
  observation. File kind, font, theme, appearance and presentation changes restart the
  request. Parsing reads the scheduler's current configuration even when marked text or
  a writer lease kept an older binding installed. Other observations restart normally.
  See [direct insertion and Return measurements](docs/perf/2026-12-12-direct-input.md).
- No `DispatchQueue.global` ad-hoc usage in new code; use structured concurrency (`Task`,
  actors) except where AppKit delegates force otherwise.

---

## 5. File & Workspace Handling

Opening a Markdown or MDX file of 64 KiB or more (decoded UTF-8 size) installs its editable
source immediately. The status bar shows “Counting…” until the first counts arrive. Smaller
files open with counts available. In the macOS and iOS editors the document session owns its
pending count, including the 300 ms pause after editing. Switching windows or files, renaming,
and Save As keep that count with the source; on iOS so do detaching and closing the editor.
The iOS editor emits a snapshot when the counts land only if it still shows that session, and
counts an edit made while text is marked (a Zhuyin composition) once the composition ends.
On iOS a statistics-only snapshot preserves a pending preview render for the same document
revision.

- **App Sandbox: ON.** All file access via user-selected URLs; persist
  security-scoped bookmarks for recents/workspaces; always wrap access in
  `startAccessingSecurityScopedResource()` pairs (helper in WorkspaceKit). Each recent item
  resolves on its own: one that cannot (an unplugged drive) is hidden but kept, and a stale
  bookmark is refreshed in place.
- Open single file: standard `NSOpenPanel` / drag onto Dock / Finder "Open With"
  (import-declare `net.daringfireball.markdown`, and export a UTI for `.mdx`:
  `app.plainsong.mdx` conforming to `public.plain-text` — the `public.*` namespace
  is reserved for Apple).
- Descriptor-backed parent capture and document/image authority fall back to `O_SEARCH`
  when directory read access is denied. A single-file Powerbox grant permits parent lookup
  without directory enumeration; ordinary read descriptors retain permission-loss behavior.
  Exact-spelling inspection in a parent that refuses listing (such a parent, or `~/.Trash`,
  which refuses it to the sandbox) compares the entry's stored name (`getattrlistat`
  `ATTR_CMN_NAME`) instead of listing, so a Trash result can be proven.
- An explicitly selected iOS single-file Markdown/MDX document that is downloading or
  offline retains its current file grant and Files snapshot for Refresh and retry.
  Availability is reported separately from document type; actual revocation still fences access.
  Recent single-file restoration uses that same availability classification and retains
  a live pending selection for Refresh/retry. Cancelled, superseded, revoked or retired
  operations cannot keep an uninstalled scope; returned writers still drain safely.
- iOS protects the recovery-first background flush with a UIKit background task. A fenced writer can retire after durable recovery and provider close. iCloud version conflicts require explicit selection and a coordinated recheck of the reviewed versions before resolution (Decision Log 2026-11-06).
- iOS recovery reads and both discard paths check the record ID against the requested
  filename. A mismatch is corrupt. Even a confirmed save or a newer checkpoint must
  leave that file intact.
- An iOS external reload rechecks its store's current proposal and lifecycle immediately
  before native installation, including proposals deferred before close. Closing holds
  the proposal without retiring its operation; failed close can resume it. Root watcher
  coalescing keeps root notices separate from byte-preserved child paths. The M0 prototype
  observes preopened replacement candidates and refuses changed candidates before attach.
  Explicit conflict reloads held by a retained close resume only for their current
  operation and authority; a later provider-loss event invalidates the proposal. M0
  rollback compares reopened bytes with the saved baseline before restoring editing,
  retaining local source under a conflict fence if the original changed while closed.
- Saves stage their temporary file beside the document and publish it with
  `renameatx_np`. A file-only grant (Open panel or Finder "Open With") refuses that sibling
  with `EPERM`; only then does the transaction stage in Foundation's item-replacement
  directory for the document (same device, never the parent itself), anchored by its own
  root authority and descriptor chain, and swap across directories with the same identity,
  expected-content, no-follow, durability and rollback checks. Folder-grant saves keep
  sibling staging. Any recovery artifact is reported at its staging-directory path;
  the emptied directory is removed. `Scripts/check-single-file-save-sandbox.sh` exercises
  this in a signed sandboxed probe under a LaunchServices file-only grant.
- Replacements clear the staging file's inherited ACL and set owner-only `0600` before
  writing bytes. They copy Finder tags and other extended attributes, the hidden flag and
  creation date before restoring the original ACL and `rwx` bits. Metadata is best effort.
  The final mode is required. New documents retain ACL inheritance and `0666 & ~umask`.
- Before staging, a save reads the destination volume through the retained parent descriptor.
  It creates nothing and fails when the mount is read-only or the volume does not advertise
  `RENAME_EXCL` (and `RENAME_SWAP` when replacing): exFAT and FAT32 for every save, Mac OS
  Extended for a replacement. Write-path `errno` becomes a typed reason (unsupported volume,
  disk full, read-only, not permitted) that the save error names together with a next step.
  File ▸ New uses the same write before it closes the current document, so a refused write
  leaves that document open.
- A document that has hard links keeps the link it was opened by. Another link's name never
  replaces it when the folder reloads, even while another process reads that link.
- A workspace folder moved away during a save, with a symlink to it left in its place, counts
  as a changed location like any other move, so that save is not reported as done.
- Window chrome: a native `NavigationSplitView` with a resizable, collapsible sidebar
  (Files / Search navigators; ⇧⌘F in a window whose sidebar is hidden reveals it in
  Search) on macOS 27+, a fixed-width sidebar in an `HStack` before
  (R17), then the document column and a right inspector for frontmatter and file details.
  Inspector intent and width are per-window scene state; visibility is derived
  (`docs/window-state-gates.md` §10.1). The window sets no minimum size of its own. The
  inspector auto-collapses when the document column cannot fit it beside Source (260 pt) and
  Preview (260 pt, so 521 pt for Split); a narrower column squeezes Source and Preview evenly
  and clips them (`docs/decisions/2026-12-07-no-window-minimum-size.md`).
- Open folder: sidebar shows the tree; filter to show only markdown-related files by
  default (`.md`, `.markdown`, `.mdx`), toggle "Show all files". Images shown so they can
  be drag-inserted. In the default mode the scan skips `WorkspaceIgnoredDirectories`
  (`node_modules`, `dist`, `build`, `.next`, `.astro`, `.build`, `deriveddata`, `.git`;
  the list Search ignores) without enumerating them; only the chain down to an open
  session's file in that root is scanned inside them. "Show all files" rescans everything.
  The iOS scan has no "Show all files" toggle, so it lists those visible folders; it only
  skips descending into hidden directories while hidden entries are off.
- File tree operations: create/rename/delete/move file & folder (Finder-style, with
  trash not hard delete). Before journaling New File or New Folder, check that the
  workspace root can stage and release the item, a cloned folder can be reopened and
  listed, and the whole root-relative destination fits the rename call (at most
  1,023 UTF-8 bytes). See [workspace item creation](docs/workspace-filesystem-contract.md#workspace-item-creation).
  Move to Trash stages the item under its own name inside a hidden
  root-level `.plainsong-trash-<uuid>` folder, removed afterwards, so the item reaches the
  Trash under that name (Finder hides dot-prefixed names there); the manual
  `Scripts/check-trash-name-sandbox.sh` checks this against the real Trash in a signed
  sandboxed probe. Watch root recursively via `FSEventStream`; debounce 300 ms,
  never more than 2 s after the first unhandled batch, so a tool that keeps writing cannot
  postpone the refresh forever. With "Show all files" off, a batch whose every path lies in a
  subtree the scan skips (an ignored directory off the chain to an open document) is
  dropped; the scan's pruning is handed to the watcher at each reload and document switch.
  Reconcile tree diff instead of full reload to preserve expansion state.
  A reload whose final proof is superseded by document/session changes retries with a
  fresh capture in the same generation; a newer reload, workspace switch, or close cancels it.
- External change to the open file: if editor is clean → silently reload; if dirty →
  non-modal banner "File changed on disk: Reload / Keep mine". A read that catches the
  file mid-replacement (its identity or size changing, or briefly unreadable) is retried
  after 0.2 s, 0.5 s and 1 s before the document detaches. A missing file detaches at once,
  and a detached document stays marked edited because its text is then the only copy. One
  that was clean when it detached and has not been edited since reloads silently when its
  file returns (a `git checkout` unlinks before it writes), instead of raising Reload /
  Keep mine. The missing-file banner's Close asks before discarding that copy. While a
  detached document is shown, Open and Open Recent refuse to replace it and say its file is
  no longer on disk (Save Copy… or Close first). That includes a text-recovery copy
  restored at launch, which holds no write authority for its old path.
- Each macOS workspace recovery store names a record file by its lowercase UUID
  followed by `.plist`, so record IDs stay unique. Loading reports a recovery
  error for any other casing of the UUID or extension and preserves the files for review.
- An active workspace search refreshes for document edits only after a 500 ms typing
  pause, and only while the Search navigator shows (an edit made while Files shows
  refreshes when Search shows again); typing never resets the search state.
- An open iOS folder search reuses cached reads on root refreshes with the same tree,
  debouncing provider notices. A per-file content notice drops only that path; changed
  trees and explicit searches read again. In-flight reads cannot restore an invalidated
  cache entry, including a size or encoding refusal.
- Each workspace window has its own `AppState` façade and `WindowState`. Windows on
  the same canonical physical root share one `WorkspaceRootContext`, indexed weakly by
  the shared `AppDocumentRegistry` (D1c). A root has one scope start, watcher, snapshot,
  generation and scan per refresh; each participant keeps its own filtered tree,
  expansion, selection, reload disposition and search. Namespace mutation is app-wide.
  Once the write fences are installed and again when they are released, each distinct
  session shown in a connected window publishes once so editors in every root can
  disable and restore image drops and pastes. Deferred refresh and image-placement
  counts stay per root, and drain services every queued root.
  A departing participant clears only its own window tasks and search, and
  retires and releases only its own documents the root does not own, under the last
  release's preflight; the last reference runs D1b release. The warm-session
  LRU is one global cache: 8 warm sessions plus every installed document. An installed
  document is an editor-binding installation or any connected window's shown session;
  it does not count toward the 8 and cannot be evicted. Other protected sessions still
  count toward the 8 and cannot be evicted; a session with an unresolved external
  conflict is one of them even when it is clean, because evicting it would orphan the
  URL-keyed conflict. Recovery Show/Keep Editor Copy reconciles
  the LRU immediately when the previous shown session becomes countable. One preview is
  created per visible document pane. A scene gets the app-owned façade whenever no open
  scene shows it, so closing the only window and reopening it works. A scene opened while
  another shows that façade refuses file and root opens and closes itself until PR D2, and
  native tabbing stays off until PR F. Closing a root saves or retires the closing
  window's own document and installations wherever they live, and releases them with
  that root's eligible sessions; only sessions the root's authority proves it owns keep
  its scope. Another root's operation recovery does not block the close, and a sibling's
  close leaves the home window's foreground autosave running. Another root, a
  standalone warm session, and any session another window shows or installs stay warm
  with their tasks, metadata, and LRU
  recency (D1b). Last-root preflight includes every session belonging to that root,
  including a session another window preserves. Preserved sessions retain the original
  security scope until eviction or final ownership release. Editor installations record
  their owning window, so delayed teardown in the closing window uses retirement.
  Adopting a warm document in another window synchronously supersedes old writers;
  the previous window can resume writing after the adopter’s last eligible installation
  is revoked. Quit waits for image placement and cleanup even if the originating window
  leaves its root. Root overlap and a root containing
  another window's installed standalone file refuse before installation and offer Show.
  Opening one file alone closes the window's folder, so a file that cannot be shown alone is
  refused before that close: one that another folder still holds, one with an uncertain last
  operation, or one with an undecided outside change. Unsaved text of the same file that a
  live editor holds through the folder is saved first. If saving at editor teardown
  failed, opening the file through a different parent, another spelling of its name or a
  hard link retries the save and finishes retirement before taking ownership. A shown or
  retired document keeps its pending disk version or unconfirmed write even without a live
  editor. The folder stays open if the previous owner cannot release the file to the new
  authority. A close that would retire two sessions at one path is refused until the old
  editor lets go.
  Same-file routing (WD1) and a user-facing New Window remain with D2.
- With no attached workspace window, New File, Open, and Open Recent wait for a scene
  that has claimed the owner. A three-second attach timeout lets the next command retry;
  a tracked façade alone does not establish that a scene exists.
- Tabs: native window tabs (`NSWindow.tabbingMode`) deferred; Phase 1 uses sidebar
  selection to switch the single editor pane (like Typora). Files selections defer out of
  the native List update, read and verify the file off the main actor, and commit only the
  latest still-current request against its installed workspace capture. Draggable filename
  labels also forward completed taps to that same deduplicated selection path, because
  native List selection alone misses those clicks on macOS 15. Publish the tree
  selection only after activation succeeds; a failed read keeps the current file selected
  and allows retrying the same row. A row that is a symbolic link opens the file it points
  to and selects that file's own row if there is one; a link that leaves the folder is
  refused. A scan installs its tree even when the file it would show cannot be read, and only
  opening the folder reports that file. A shown file without a row, such as a hidden file,
  stays shown after a refresh, with no row selected. Multiple open
  `DocumentSession`s stay in that global LRU, so switching files is instant.
  A failed or fenced eviction candidate is retained and protected for the whole trim
  pass; each candidate is tried at most once per pass. The cache may exceed 8 while
  saves cannot complete, preserving unsaved content until a later trim can succeed.
  A session no App structure still owns (a file replaced while no editor shows it, an
  untitled document, or a restored recovery copy after Stop Tracking) releases its ownership
  records on document switch, on editor-binding removal, or when its last external read ends,
  before its object identity can be reused. An abandoned session is not read again.

---

## 6. Editor (EditorKit)

### 6.1 Base component

`STTextView` (AppKit, TextKit 2) hosted in `NSViewRepresentable` (`MarkdownEditorView`).
Configure: line numbers gutter (toggleable), invisible characters off, wraps lines,
variable-width font allowed (default: SF Mono 13 for source mode).

Line numbers are EditorKit's `EditorLineNumberGutterView`, which `EditorScrollView` tiles
left of the clip view; STTextView's `showsLineNumbers` gutter stays off (it rebuilt one view
per visible line and counted the paragraphs above the viewport on every layout pass). The
gutter only draws: the laid-out viewport fragments it shows, numbered from the shared
`EditorScrollLineIndex` (only `\n` starts a line), on the painted baseline of each source
line's first visual line (STTextView raises lines by half their line-height multiple's
extra height). Its width follows the line count's digits with hysteresis and never
changes while marked text is composed. It clips to its bounds and fills only the dirty
rect inside them: since macOS 14 `draw(_:)` can get a wider rect, and the opaque fill
then hid the whole text column (2026-11-17).

**Abstraction rule:** App/ and MarkdownCore/ must never import STTextView types. Only
EditorKit knows the concrete editor. This keeps the Phase-2 WYSIWYG swap and any library
replacement local to EditorKit.

### 6.2 Syntax highlighting

- `MarkdownHighlightService` runs tree-sitter parsing off the main actor and applies
  highlight attributes to the visible range; the façade keeps a later Neon swap local.
- Highlight requests include 1–4 Ki UTF-16 units of padding on either side. Viewport
  observations inside the pending/completed window reuse it without publishing a
  SwiftUI update. Edits, document/appearance changes and WYSIWYG selection changes
  still restart the revision-fenced scheduler; fence/frontmatter context is expanded
  once per source highlight, off the main actor.
- Fenced-code state has one definition, `MarkdownFenceScanner` (MarkdownCore), shared by
  the visible-range expansion, the Enter fence helper (§6.3) and MDX component
  completion (§6.5). CommonMark §4.5 per line (`\n`, `\r`, `\r\n`): a run of ≥ 3
  `` ` `` or `~` after ≤ 3 spaces (the Enter helper accepts any spaces/tabs, for
  list-item fences); a backtick opener's info string has no backtick; only the same
  character, at least as long, followed by nothing but spaces/tabs, closes; a leading
  `---`/`+++` frontmatter block closed by the same marker is skipped. It walks native
  UTF-8 storage with `memchr` (bridged strings as UTF-16) and returns UTF-16 offsets.
  Its `frontmatter(in:)` block is also the one the math insertion guard (§6.4),
  frontmatter key completion and sibling key scraping (§6.5) read; the preview's
  `closedFrontmatterEnd` applies the same rule to `---` blocks.
- Applying a highlight skips runs whose stored attributes already equal the new ones:
  re-setting equal attributes still marks the run edited, and TextKit then re-typesets
  every visible paragraph. Source runs without an explicit paragraph style keep the editor's
  default so highlighting a new viewport does not remove the configured line spacing
  and move the selected line offscreen.
- On iOS, source installed in the editor and the first edit in an empty document carry the
  theme's base font and color themselves. An empty text storage has nothing to inherit,
  so plain text there would be black 12 pt text, invisible in dark mode.
- Two-layer markdown grammar: `markdown` (block structure) with `markdown-inline`
  injected, then language injections inside fenced code blocks keyed by the info string.
- Frontmatter fences (`---` or `+++`) start at column zero; a leading U+FEFF before the
  opener is skipped, as tree-sitter and the preview skip it. A matching closing fence
  may end at EOF after optional spaces or tabs. Full and visible-range highlighting
  cover the block through its last source character and use `tree-sitter-yaml` for the
  keys of `---` blocks only, since `+++` holds TOML.
- `.mdx` files: tree-sitter has no mature MDX grammar. Strategy: parse with the markdown
  grammar; add custom injection queries that route `html_block` / `html_inline` nodes and
  top-level `import`/`export` lines to the `tsx` grammar. This yields good-enough JSX
  highlighting. Known limitation: multiline JSX expressions containing blank lines may
  mis-highlight — acceptable for Phase 1; revisit with a dedicated MDX grammar later.
- Theme: semantic capture names (`@markup.heading`, `@markup.bold`, `@string`,
  `@keyword`, …) mapped to a `EditorTheme` struct (colors + font traits). Ship
  `default-light` and `default-dark`, follow system appearance.
- Style targets in source mode (Typora-like source styling): headings bold & scaled
  slightly, bold/italic spans rendered with the actual trait, inline code with background
  pill, links colored, fence blocks with subtle background band.

### 6.3 Editing behaviors (all in EditorKit, unit-test the pure parts in MarkdownCore)

- **List continuation:** Enter inside `-`/`*`/`1.`/`- [ ]` list inserts next marker
  (renumbering ordered lists); Enter on an empty item removes the marker (exits list).
  Both apply only with the caret at or after the end of the marker (and checkbox).
  Before that point Enter is the text view's plain newline, as in a paragraph, so no
  second marker lands in front of the existing one.
  Tab / Shift-Tab indents/outdents list items, including every list item overlapped by
  a multi-line selection. An ordered marker has 1–9 digits (CommonMark §5.2); a longer
  number is paragraph text, which keeps the renumbering arithmetic far from `Int` overflow.
  Every Enter helper (list, code fence, table) inserts the line's own terminator (the
  previous line's on the last line), so CRLF and CR documents never gain mixed endings.
  On a line inside fenced code (either marker, any indentation) the list and table Enter
  helpers do nothing, so a `diff` block's `- old` line or a Markdown table example stays
  code and Enter is a plain newline.
- **Auto-pairing:** `_`, `` ` ``, `(`, `[`, `{`, `"`, `<` (mdx) auto-close at the
  caret. `*` wraps a selection as italic (`*…*`) but does not auto-close at a bare
  caret so bullets and manually typed italics stay natural. Wrapping: with a selection,
  typing a pair character wraps the selection. Skip-over on closing char except for `*`.
  At a bare caret, `_` and `"` straight after a letter, digit or combining mark do not
  auto-close: CommonMark never opens emphasis with an intraword `_` (`snake_case`), and a
  `"` there is an inch mark or a closing quote. An `_` also stays unpaired after
  connector punctuation, including another `_` (`foo__bar`, `___`).
  A backtick typed at a bare caret straight after two backticks is not paired, so typing
  three in a row leaves exactly three and the code fence helper sees a bare opening fence.
- **Code fence helper:** typing ``` ``` ``` then Enter auto-inserts closing fence and places
  cursor inside; so does Enter at the end of ``` ``` ``` followed by an info string without
  a backtick (```` ```swift ````). Language autocomplete opens on the first info-string
  character typed after the fence and narrows with each one, not on the bare fence, so
  Enter right after ``` ``` ``` reaches this helper (⌃Space there still lists every
  language). When no alternatives remain (e.g. `swift`), the list closes and the first
  Enter closes a new fence. With the list open, Enter accepts the selected row. The first row keeps the
  typed identifier, including its case. Use ↓ to choose another language, then Enter.
  A second Enter closes a new fence. Language completion and Enter ignore one leading
  document BOM before a fence. The BOM stays in the file and contributes no indentation.
  Callers of `typingExtendsFenceInfo` omit that one BOM at document offset zero.
  U+FEFF on a later line or after the first BOM remains part of the prefix.
  A fence example inside a closed frontmatter block offers no language suggestions.
  Inside an open block or on the opening line of an
  existing closed block, Enter inserts an ordinary newline. A later unclosed block has
  no effect. A fence-like line four or more columns deeper than the opener, such as
  indented code below a new root-level fence, is that block's content and never its
  closer. While the user is typing a new opener and its info string, the editor
  distinguishes that opener from an existing one so it can preserve blocks below it,
  including blocks whose opening and closing markers look identical. Backspacing
  within the info string keeps the new opener active, even just before a newline.
  A new document identity, a different binding or revocation ends that tracking,
  even when the installed text and caret are identical. On macOS, pass the
  installed editor to revocation even after dismissing completion. Updating
  the same binding without replacing the source preserves fence tracking.
  On iOS, if UIKit reports no selection, use the storage edit range for fence
  tracking without recording a keystroke range.
- **Smart paste:** pasting a URL over selected text creates `[selection](url)`. A
  URL containing parentheses, angle brackets or backslashes quotes the destination in
  angle brackets and escapes each literal angle bracket and backslash. Ordinary queries
  and fragments keep their source spelling. A URL with ASCII control characters falls
  through to ordinary paste. Pasting an image from clipboard saves it to `assets/` (configurable, relative to the file) and
  inserts `![](path)`. For a TIFF-only clipboard, the PNG contains the first TIFF
  image at its native pixel dimensions. Later images can belong to different pages
  even when they have the same point size. Drag-in image files insert relative-path links (copy into
  `assets/` if outside the workspace). A URL here is `http(s)://` with a host, another
  `scheme://…` with content after `://` (FTP, file or app links), or `mailto:` or `tel:`
  with content after the colon. The schemes `javascript`, `vbscript` and `data` (any case)
  always paste as text, as do `localhost:3000` and `Foo::bar`.
- **Dragging selected text:** the picture under the pointer shows the visible part of the
  selection and starts exactly on top of it. It is drawn by EditorKit
  (`EditorTextDragPicture`), because STTextView's own is misplaced and drops text from wrapped
  lines. A drop outside the dragged text moves it, as one Undo step. A
  drop on the dragged text, either end included, changes nothing: the selection comes back
  and no Undo step is left. The drop is also refused, and nothing moves, when the text
  changed during the drag, when the view first has to install App's newer source, and during
  an IME composition. If App refuses writer activation, the editor restores the selection
  and typing style only while the original source is still installed. A newer source keeps
  its clamped caret. Read-only editors refuse internal moves. Text from another view or app
  and image files still drop normally after an interrupted local drag.
- **Table helper:** Tab/Shift-Tab navigate cells. Tab at the last cell and Shift-Tab at
  the first keep the current selection without inserting text. If the selection extends
  into a list below the table, the same keys can still indent or outdent the selected
  list items. Enter at the end of the header adds
  the first body row below the delimiter. Enter at the end of a body row adds the next row. `Format Table`
  command (⌥⌘F) realigns pipes, preserving edge cells when outer pipes are omitted
  and treating escaped pipes as cell content. As in GFM, a table starts at the header row
  directly above its first delimiter row: earlier lines that merely contain `|` stay
  paragraph text, and a delimiter row with no header is not a table. Formatting keeps each
  row's own line terminator. A line with only escaped pipes or a lone outer pipe separates
  tables. The delimiter row must match the header's cell count. A delimiter cell contains
  hyphens with an optional colon at either end. Those characters are ordinary cell text
  in the header and body. Pure formatting function lives in MarkdownCore. Cell widths are
  monospace cells per grapheme: two for East Asian Wide and Fullwidth characters (UAX #11)
  and emoji, none for combining marks and invisible format characters, and one for
  everything else, East Asian Ambiguous punctuation such as `’`, `—` and `…` included.
- **Cut and Delete with several selections:** ⌘X and Edit ▸ Delete remove every selected
  range as one edit, one App publication and one Undo step. The caret ends up at the first
  range, as after the Delete key. App takes all of the ranges or none: a refused edit, a view
  that first has to install App's newer source, and an IME composition all leave the text
  undeleted, although Cut has already copied the selection. With only carets, neither command
  does anything. A trailing caret still allows Copy, Cut and Delete when another range
  has text. Undo selects the last nonempty range in selection order. A rejected publication
  restores grouped selections and their direction. Read-only editors and active compositions
  disable Cut and Delete. Copy requires a selectable editor and skips empty carets.
  A single editable selection keeps STTextView's own deletion.
- **Checkbox toggle:** ⌘L toggles `- [ ]`/`- [x]` on current line(s).
- **Line-break conversions:** Format ▸ Line Breaks › Convert Soft Breaks to Hard Breaks…,
  Convert Hard Breaks to Soft Breaks… and Convert Soft Breaks to Paragraphs… (no
  shortcuts) convert the focused editor's selection, or the whole document when nothing is
  selected. `LineBreakConverter` in MarkdownCore plans soft → hard (append `\`, not two
  spaces), hard → soft (remove a trailing `\` or the 2+ trailing spaces) and soft breaks →
  paragraphs (a blank line at each soft break, keeping `>` markers and list indentation; a
  lazy line gains its containers' prefix) over the line breaks the selection overlaps or
  the whole document. It returns minimal edits, keeps each line's `\n`, `\r\n` or `\r`,
  and only touches breaks between two lines of one paragraph: never code, `$$` math, HTML
  blocks, tables, frontmatter, MDX ESM/JSX/expressions, headings, thematic breaks,
  definitions or a paragraph's last line. Breaks where the edit would change inline syntax
  or block structure are skipped and reported with a reason. `MarkdownParagraphScanner`
  finds paragraphs as the preview's micromark pipeline does and reports none where it is
  unsure (`docs/decisions/2026-12-06-line-break-conversion-engine.md`).
  Every command first shows a sheet on the window (an informational alert, macOS HIG;
  Typora has no equivalent): converted and skipped totals, the first 100 skipped breaks
  by line number with reasons, and a count of any remaining skips.
  Convert (Return) applies; Cancel (Escape) changes nothing; with
  nothing to convert the sheet only explains, with OK. The sheet always opens, so a
  whole-document conversion never happens unannounced. Convert writes the plan's combined
  edit as one writer-activated change and one Undo step, through Replace All's single
  authorized insert (WYSIWYG folds are suspended for the write); a plan whose source
  changed while the sheet was open, such as by a reload, is refused with a beep. The
  commands work in every layout mode and reach only the editor on the key window's
  responder chain, so they do nothing while focus is in the sidebar, the preview or the
  find bar; focus is back in the editor after the sheet. With IME marked text the command
  beeps and shows no sheet: composition is read at the command boundary, not observed per
  keystroke to disable the items
  (`docs/decisions/2026-12-12-line-break-conversion-commands.md`).

### 6.4 Formatting commands & shortcuts

Text-changing Markdown commands refuse a UTF-16 selection whose start or end splits a surrogate
pair. A selection may cover an entire supplementary scalar or an individual combining mark.
Tab and Shift-Tab can navigate from any in-bounds position in a table to a complete cell.
Format Table advances the restored caret to the end of a scalar if the new padding would otherwise split it.

| Command | Shortcut | Behavior (toggle, selection-aware) |
|---|---|---|
| Bold | ⌘B | `**…**` |
| Italic | ⌘I | `*…*`. Italic on `**word**` gives `***word***` and on `***word***` gives `**word**`. A literal `*` between spaces, as in `2 * 3`, stays inside the selection when toggling italic off. |
| Strikethrough | ⌃⌘X | `~~…~~` |
| Inline code | (Format menu; ⌘E is Use Selection for Find) | `` `…` `` |
| Use Selection for Find | ⌘E | set find pattern from selection; does not show bar |
| Find and Replace… | (Edit menu, no shortcut; ⌥⌘F is Format Table) | show the find bar, expand its replacement row, focus/select the query |
| Replace | (Edit menu, no shortcut) | replace the current match and advance; only while the bar is visible and the row expanded |
| Replace All | (Edit menu, no shortcut) | replace the exact match set at invocation as one undo step. The button and menu recheck [eligibility](docs/editor-replace-gates.md#53-replace-all-ceiling-progress-and-cancellation) before preparation and commit. |
| Link | ⌘K | `[sel](cursor)` |
| Insert Inline Math | (Format menu) | `$x$` with `x` selected, or wrap a single-line selection as `$sel$`; inside an existing formula selects its content instead; refused (beep, no edit) in frontmatter, code, next to an unescaped `$`, or when the selection to wrap contains CR, LF, CRLF or a literal `$` (including one followed by a combining mark) |
| Insert Display Math | (Format menu) | `$$` block padded to paragraph breaks; inside an existing formula selects its content; refused (beep, no edit) in frontmatter, code, or on list/quote/heading/table lines |
| Heading 1–6 | ⌘1…⌘6 | replace line prefix |
| Paragraph | ⌘0 | strip heading prefix |
| Quote | ⌘⇧Q | toggle `> `; removing a quote keeps the caret on its line, mapping positions inside the marker to its start and preserving preceding indentation |
| Code fence | ⌘⇧K | wrap selection in fences |
| Toggle preview pane | ⌘⇧P | show/hide right pane |
| Toggle sidebar | ⌃⌘S | native View › Show/Hide Sidebar (`SidebarCommands`; macOS 27+ split view only) |
| Toggle inspector | ⌃⌘I | View › Show/Hide Inspector (`InspectorToggleCommands`, key window) |
| Appearance | (View menu submenu, no shortcut) | System / Light / Dark for the whole app (§11); enabled with no document open |
| Editor Theme | (View menu submenu, no shortcut) | built-in and imported editor themes, as in Settings › Editor (§11) |
| Format table | ⌥⌘F | |
| Convert Soft Breaks to Hard Breaks… / Convert Hard Breaks to Soft Breaks… / Convert Soft Breaks to Paragraphs… | (Format ▸ Line Breaks, no shortcuts) | confirmation sheet, then one Undo step; selection, or the whole document without one (§6.3); beep during IME composition |
| Toggle checkbox | ⌘L | |
| New file | ⌘N | workspace: dedup `Untitled.md` at root; single-file: save panel |
| Save As… | ⇧⌘S | File menu: write the current text to the chosen file and keep editing it there; the original keeps its on-disk bytes. Uses Missing File Save Copy's write and ownership checks; choosing the current file is a plain Save; for a missing file it is that banner's Save Copy |
| Print… | ⌘P | File menu: print the captured light-theme PDF through the standard panel |

Code fence wraps the selection with each fence on a line of its own, or inserts an empty
block at a bare caret. Text before the selection on its line stays above the opening
fence, text after it moves below the closing fence, and a selection that ends with a line
break closes on the next line. The closing fence always ends with a line break of its own
there, so a blank line or the document's final line break after the selection stays. The
fences use the line's own terminator. Selecting a whole block, fences included, unwraps it.

All commands appear in the menu bar (Format menu) — menu first, shortcut second, so they
are discoverable and scriptable. Format menu actions route through the AppKit responder
chain so commands apply to the focused editor in the key window; if focus is in the
sidebar or preview, the formatting command no-ops instead of falling back to another
editor.

If the editor rejects a math insertion, the original selection and undo history are preserved.
An accepted math insertion is one undo step, separate from adjacent typing.
Redo of an accepted math insertion reselects the formula content, including after a same-length replacement.

### 6.5 Completion engine

UI: STTextView's completion window (or custom NSPanel if insufficient). Trigger: typing
the trigger characters below, or ⌃Space manually. Engine is pure Swift in MarkdownCore:
`complete(text:cursor:workspace:) -> [Completion]` — fully unit-tested.

| Context | Trigger | Completions |
|---|---|---|
| Line start | typing `#`, `>`, `-` … | snippet list: headings, table skeleton, fenced block, task item, frontmatter block (only at file top) |
| After a fence marker (three or more `` ` `` or `~`) | each info-string character (not the marker itself) | language ids (`swift`, `ts`, `python`, `mermaid`, …); none on a line inside an open fence (any indentation), where the run is code or the closing fence, or after a `` ` `` that follows a backtick marker's text, where the run is inline code |
| Inside `](` or `](./` | `(`, `/` | workspace-relative file paths (md files and images), anchors `#heading` within current file |
| Inside `![](` | `(` | image files in workspace |
| Emoji shortcode | Type the second alphanumeric character after `:`, as in `:sm` | Insert the Unicode emoji |
| Frontmatter block | line start on a content line of a closed `---` block | keys: `title`, `description`, `date`, `tags`, `draft`, `slug` + keys learned from sibling files in workspace |
| `.mdx` after `<` | `<` | uppercase local names from single-line default, named, aliased and namespace imports in the first 200 physical lines, including compact forms such as `import{Card}from'ui'` and excluding type-only imports such as `import type{Card}from'ui'`. A malformed clause (invalid binding, missing `}`, empty entry or namespace `* as UI` inside braces) suppresses the whole line. Empty braces and one trailing comma after a named binding are valid |

Ranking preserves prefix over fuzzy matches, recent-item boosts, natural label order
and source order for ties. When fence languages have alternatives, the typed
identifier appears once at the top with its original case, ahead of recent matches.
Accepting that row dismisses the request without editing or updating recent items.
An unmatched identifier or a sole case-insensitive exact match closes the list.
Compute asynchronously and show at most 50 rows including the typed identifier.
Manual and automatic completion share one queued request. The editor must be
editable, selectable and first responder in its key window, with an empty
selection and no marked text. A single non-whitespace character at the same
caret refreshes a pending or visible list. A closing `)` ends the list immediately.
A closing `>` ends MDX component suggestions but can continue a snippet or a
link destination. Typing `:` continues only a displayed file path, image path
or heading anchor list. It cancels a lookup whose kind is still unknown and
leaves Return and Tab with the editor after `:smile:` or a YAML key such as
`title:`. Skipping over a paired closer also ends the list. A dismissed
list alone never triggers a refresh.

A native trigger belongs only to the replacement that passed writer preflight.
An abandoned edit cannot trigger suggestions on a later change. Reuse the
installed source snapshot while its revision and native buffer are synchronized.
Invalidate old items when an edit starts, keeping the window for new results.
Return and Tab during a refresh reach the editor once if the displayed rows
belong to the previous edit. Option-Return and Option-Tab dismiss either current
or stale suggestions and send the original command to the focused editor once.
Close the list if no results match, if TextKit
cannot present them, or if the current request is cancelled. A late result
cannot close or replace its successor.

Cancel pending work and dismiss the list when focus or key-window status is
lost, the editor is disabled, detached or moved to another window, the selection
leaves the request, composition starts, writer preflight or source publication
is rejected (even if the text matches), the source or binding changes
(even with identical text), or the user dismisses the list. Returning to the
old caret or window cannot revive an item. Only accept an item from the
current request for the originating editor and selection. Writer authorization
still applies at insertion.

Inside fenced code only the language row above applies. A fence counts as open here when both the
CommonMark rule and the any-indentation rule of `MarkdownFenceScanner` say so; under the second,
a closing fence four or more columns deeper than its opener is content. An indented code block that
shows an opening fence therefore does not end completion for the rest of the file, and one that
shows a closing fence does not end the fence around it.

Row labels keep their normal colors on the selected row: STTextView fills that row white in
the light appearance and translucent in the dark one, so AppKit's emphasized (white) label
style for a selected row would leave it looking empty.

Workspace paths and sibling frontmatter keys are read once per installed workspace capture
and current file (keys from a `---` block that closes within the first 32 KiB of up to 50
siblings, no digest); a typing pause recomputes only heading anchors and MDX component
names, and `completionWorkspace` republishes only when its value changes literally.
The document scan skips closed leading frontmatter and fenced examples, including
an opening fence after a leading BOM. It counts CRLF as one line break and offers
no completions between its two units. ATX heading suggestions reserve earlier anchors in document
order, including generated suffixes and literal titles such as `title-1`. For plain
text, match the preview's contextual lowercase and whitespace rules and distinguish
composed and decomposed spellings. Replace NUL with U+FFFD before lowercasing.
The preview derives the final IDs from rendered
heading text. Completion uses the source title, so inline markup can still change
the rendered slug.

---

## 7. Preview (PreviewKit + preview-src)

### 7.1 Web view setup

- In macOS split view, Undo and Redo from the focused preview use the same native
  history and Edit menu validation as Source, without moving focus. Only the editor
  that published the current document revision and still owns the writer for
  that window is eligible. Menu lookup never acquires the writer. Marked text,
  an external resolution in progress, writer release (even on identical Reload)
  and adoption by another window all block routing.
  A whole-source write does not register an undo step. Switching document bindings
  or installing different source from outside the editor (an App whole-source write,
  reload, writer activation or reconciliation) discards stale undo and redo ranges,
  including the edit still being published.
  Rename, Move and an identical Reload release the writer but keep the text and its
  history. In Source, the next Undo, Redo, paste, text drop from another view,
  Services, yank or word-case edit takes the writer back before it changes the text,
  as typing does, even if the view has not received the new revision yet.
  A read-only editor or an active composition blocks paste, drop, Services insertion,
  yank and word-case edits before writer activation. A blocked paste or drop cannot
  start image placement. An outstanding placement checks editability again at commit.
  Disabling input cancels marked text and restores any source it temporarily replaced.
  Thumbnails recover without another keystroke. Navigation waiting for composition
  retries when selection is available. A late IME update leaves both undisturbed.
  A refused Services insertion or external text drop reports failure even if the
  pasteboard read succeeded.
  Paste, Services, yank, word-case commands and text dropped from another view first catch
  up with App's revision. If the source has changed, the whole command is refused at every
  caret, never applied to some of them. Typing or pressing Delete at several carets after a
  cancelled composition follows the same rule; a commit still merges from its retained base.
  When one native command edits several ranges, Source submits the result once.
  Typing and keyboard deletion at several carets use native text replacement.
  Decomposing Backspace removes one component at each insertion point and retains
  each distinct resulting caret.
  If two keyboard deletion ranges overlap, Source refuses the entire command
  before changing the text. Adjacent ranges remain valid.
  Single-selection behaviors such as pairing, skip-over, list continuation and
  automatic completion do not run in the middle of a multi-range command.
  An exact rollback restores every selection and keeps earlier Undo and Redo.
  An accepted command is one Undo step, and Undo and Redo each submit once
  ([multi-range history](docs/decisions/2026-12-23-multi-range-source-history.md)).
  With several selections, Cut and Edit ▸ Delete check all ranges together (§6.3).
  A rejected publication revokes Preview's target even when the text already
  matches. Keep Mine with unchanged source preserves prior Undo and Redo. So do
  refused typing, paste, text drops from another view, Services, yank, word-case and math commands, composition
  commits and Replace operations that restore their exact starting revision and text; the
  refusal itself is not registered. Formatting and Find remain focus-specific.
- One `WKWebView` per editor pane loads the bundled `index.html` once and
  stays alive (re-render via JS, never reload the page per keystroke). Only the editor
  view's `@StateObject` state owns its `PreviewController`: closures stored on the
  controller or handed to AppKit views capture the objects they use, never the view
  struct, so closing the workspace root releases the controller and its web view.
  The controller (and so its WebContent process) is created the first time the preview
  pane is shown (`LazyPreviewController`); a source-only window has none. Hiding the pane
  keeps it. After a WebContent termination a live controller reloads the page and
  re-submits its newest render under a new render ID, giving up after three terminations
  without a completed render (each later render retries once); export controllers fail.
  Only iOS arms the one-shot 2.5 s silent-initial-page retry; macOS retains its normal
  initial load. A retry with no navigation token probes the current page when ready
  arrives, and accepts only a protocol match from the current page generation.
- iOS production keeps the preview provider available to the frozen scene contract,
  while its first navigation is deferred until the preview pane is requested. The
  source-only layout therefore avoids the bundled page startup path. iOS uses
  `WKWebsiteDataStore.nonPersistent()` for this bundled, offline preview so its
  website data stays in memory instead of accumulating a persistent WebKit cache.
- **Security:** strict CSP (`default-src 'none'; script-src 'self'; style-src 'self'
  'unsafe-inline'; img-src asset: data: https:`), `isElementFullscreenEnabled` off, and
  no remote loads by default. Two layers enforce Allow Remote Images. The JS layer still
  removes remote `<img>` `src` values unless the preference is on, and even then it
  permits only `https:` images. The network layer is a WebKit content rule compiled once
  on the first preview controller (`WKContentRuleListStore`) and swapped without
  reloading the page. The next list is added before the previous one is removed, so the
  overlap stays fail-closed. Off blocks every `http:`/`https:` and `ws:`/`wss:` load; on
  blocks those loads except `https:` images. On the `file://` preview page that CSP does
  not stop remote script, style, or font; the content rule does. Every preview and export
  `WKWebView` is created by `PreviewController` and installs the blocking list before the
  page loads. A new web view, including print or Quick Look, has to go through that
  controller. `make lint` is a textual guard for production Swift and Objective-C, not a
  Swift parser. It scans all non-test targets from the resolved `project.yml` spec and
  package `Sources` directories, including a new extension target outside App/AppIOS.
  WebKit imports are limited to PreviewKit and the three export adapters that only name
  WebKit types. SwiftUI `WebView` and `WebPage` calls are rejected. Direct `WKWebView`
  and `WKWebViewConfiguration` calls are allowed only in the controller's two factory
  files. Aliases, subclasses, `.self`, bare `.init`, inferred `.init`,
  `type(of:).init`, and dynamic lookup of a `WK` class are rejected as well, including
  `.m` and `.mm` sources. Concatenated class names and `removeAllContentRuleLists()` are
  outside the guard. Link clicks stay in JavaScript (`preventDefault` plus
  `linkClicked`), so the rule does not take over external opening. If the blocking list
  fails to compile, the preview page is not loaded and the failure is shown. That result
  is not cached. The same controller tries again once, off the typing path, and again
  when another document is shown. If only the https-image exception fails, the preference
  is treated as off. Export keeps the blocking list for its whole life and will not tell
  JavaScript that remote images are allowed.
- **Local assets:** custom scheme `asset://` via `WKURLSchemeHandler`. JS rewrites
  relative image/link `src` to `asset://<workspace-relative-path>`; the handler resolves
  against the current file's directory / workspace root. Render payloads carry an opaque
  `assetRootID`; local image URLs include it as a query token so a root change invalidates
  retained image loads, and delayed requests with an obsolete token are rejected. The handler enforces path containment
  (reject `..` and symlink escapes outside the workspace). It serves PNG, JPEG, GIF, or
  WebP up to 10 MiB, and UTF-8 `.svg` up to 1 MiB when `SVGImageValidator` admits it:
  no DOCTYPE or non-UTF-8 declared encoding, no script, `foreignObject`, XHTML elements, event
  handlers, or external references (CSS is scanned after decoding escapes, SMIL values included),
  at most 50,000 elements and depth 256. An admitted SVG is served byte-for-byte as
  `image/svg+xml; charset=utf-8` with `X-Content-Type-Options: nosniff` and response
  `Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'` (a
  document-mode backstop; image mode is the barrier). Without those headers the request
  fails. Validation runs off the main actor; the reader's file and the requested file
  must agree on being SVG, and the Mac reader reads only a regular file, bounded. `data:image/svg+xml` and inline
  `<svg>` stay blocked. HTML and PDF export do not embed SVG yet. Other active or
  ambiguous formats are rejected.
- Link clicks: intercepted in Swift. `http(s)` → `NSWorkspace.open` (external browser).
  Relative `.md`/`.mdx` → open that file in the editor. The `href` arrives percent-encoded
  (remark encodes non-ASCII and spaces), so the App cuts the query and fragment, decodes the
  path and opens it only when it is a scheme-less relative path. A workspace target is
  selected in the sidebar with its folders expanded; an outside target follows the Open rule
  and is loaded before the workspace closes, so a file that cannot be read (the sandbox
  grants none the user did not pick) or does not exist shows an error and leaves the
  workspace open. `#anchor` stays in JavaScript
  and scrolls the preview to a generated heading ID (Unicode and duplicate headings supported).
  On iOS, PreviewKit also owns external browser opening; production scene observation
  must not open its informational external-link event a second time.

- Export as PDF and Print share the [page planner](docs/decisions/2026-12-12-pdf-page-planning.md).
  Only empty space can move across a page break. A line or atomic box starting at the
  break belongs to the following page. The half-point tolerance for merging measured
  spans never increases the capture height or raster area budget.

### 7.2 JS pipeline (preview-src)

Two unified pipelines selected by `fileKind`:

- `md`: `remark-parse` → `remark-gfm` → `remark-frontmatter` → `remark-math` →
  `remark-rehype` → `rehype-katex` → custom rehype plugin `rehype-source-lines` (adds
  `data-line` from AST `position` to block elements) → `rehype-stringify`.
- `mdx`: same + `remark-mdx`; a custom remark plugin transforms `mdxJsxFlowElement` /
  `mdxJsxTextElement` / `mdxjsEsm` nodes into placeholder HTML (§9) instead of compiling.
- Line breaks (§11): with `lineBreaks: "preserve"` both pipelines run `remarkLineBreaks`
  (`src/line-breaks.ts`) before `remark-rehype` (and before the MDX placeholders). It turns
  each line ending left in an mdast `text` node, which is only ever a soft line break, into a
  `break` node, so it renders `<br>`. Code, inline code, math, raw HTML, frontmatter and MDX
  expressions are not text nodes and keep their line endings. MDX `<pre>` and `<code>`
  elements do hold text nodes, but they are code and a `<pre>` already shows its line
  endings, so `remarkLineBreaks` skips them as well. `standard` (the default)
  leaves CommonMark's soft breaks alone. The preserve pipelines are built on first use, and
  a changed setting makes a new `SegmentedRenderer`, so no cached segment of the other
  setting is reused.

Both run through `SegmentedRenderer`. It cuts the text at verified block boundaries and
re-renders only changed segments, returning the exact whole-render string. A cut inside an
open construct retries past where it closes. A document that does not parse
renders whole, with no segment pass while that holds, and so does one with a footnote
definition inside another block; ESM after an import merges segments
(`docs/decisions/2026-10-24-preview-segmented-render.md`). A link definition may stand in
any segment: each segment renders with the document's definitions it may refer to, and a
changed definition re-renders only those
(`docs/decisions/2026-12-31-link-definitions-in-segments.md`). Footnote calls are numbered when
the segments are joined, and the footnote section is a last segment of its own
(`docs/decisions/2026-12-31-footnotes-in-segments.md`).

For segmented Markdown with ordinary blocks, the bridge parses and patches the changed
range and shifts the retained suffix's source lines after insertions or deletions.
See `docs/decisions/2026-12-01-preview-markdown-dom.md`.

Each segment or whole render typesets equal plain-text formulas once per display mode.
The bridge carries the serialized KaTeX fragments separately and keeps a live formula's
children when its complete markup matches. Source positions belong to each occurrence.
See `docs/decisions/2026-11-28-preview-math-fragments.md`.

Post-render in browser: `highlight.js` handles non-Mermaid code fences. A fence with no
info string auto-detects its language only up to 4,000 UTF-16 units
(`AUTO_DETECT_MAX_LENGTH`); a longer bare fence renders as plain text, because
auto-detection cost grows superlinearly with line length. Before the live
DOM patch, Mermaid fences become `div.mermaid-rendered` placeholders carrying the exact
fence source, its Mermaid-fence ordinal, and the current Mermaid-theme generation.
`morphdom` keeps a matching successful live wrapper. A changed wrapper receives the new
descriptor and `.mermaid-pending` state while retaining its previous SVG children only
as a stale visual until rendering settles; pending wrappers are never authoritative,
and success or `.mermaid-error` replaces those children. Remaining placeholders use a
64-entry success-only LRU keyed by the exact JavaScript source string + ordinal tuple,
and misses call `mermaid.render` (the first miss loads `mermaid.js`, §7.4; a failed load is
an ordinary `.mermaid-error` and the next render retries). Exact-string comparison, not the removed 32-bit djb2
hash, authorizes reuse. The ordinal is part of the key because Mermaid output embeds its
render ID in SVG IDs and references; reusing one SVG string for identical fences at two
positions would duplicate IDs. Inserting or removing a fence therefore deliberately
invalidates every shifted following ordinal. Concurrent identical misses coalesce in a
separate in-flight table with the same 64-entry bound. Failed renders remain
`.mermaid-error`, are not cached, and retry on the next render. A preview-theme change
reinitializes Mermaid, clears both tables, and re-renders every visible diagram because
the theme is baked into its SVG. Checkbox inputs remain enabled and clickable. A click
reaches a mounted editor as a native one-character edit (`EditorCommandProxy.replace`),
its own ⌘Z step, with the caret after it. The click leaves focus in the preview, which
routes Undo and Redo to that step (§7.1). A refused insertion or rejected publication
preserves the selection and leaves no undo step. The editor takes it only with the clicked
session's binding installed at the clicked revision, the expected character in place, and
no WYSIWYG projection, marked text, pending writer lease or deferred document switch. The
editor checks the binding, revision and expected UTF-16 text again after writer activation.
If the editor is absent or refuses the click, App uses the same source range for a
whole-source update. After a refusal, App rechecks that the same session is still
shown at the clicked revision and that neither an external reload nor Keep Mine
fences the edit. During composition the editor retains its marked text. On commit,
the existing three-way reconciliation preserves a compatible edit and the checkbox.

DOM update: render to HTML string → prepare Mermaid placeholders → `morphdom` patch
against live DOM (retaining a changed diagram's prior SVG while pending) → resolve
pending Mermaid wrappers. This preserves unchanged Mermaid SVG DOM, unchanged
highlighted-code DOM, scroll position, and image loads.

Frontmatter is **not** rendered as a table in the preview body; it is stripped (shown in
the Frontmatter panel, §10). Optional toggle to show it as a styled block. A leading `---`
with no closing fence is not frontmatter in the preview: `remark-frontmatter` runs only
when the block closes (`src/frontmatter.ts`), because its concrete construct otherwise
stops lists and block quotes from opening anywhere in the document. The `---` renders as
a thematic break; the inspector still reports the missing closing delimiter (§10).

### 7.3 Swift ↔ JS bridge protocol

`window.webkit.messageHandlers.bridge.postMessage(...)` (JS→Swift, read field by field from
the Foundation body, never through `JSONSerialization`) and
`window.PlainsongBridge.receive(message)` (Swift→JS). `render` and `exportHTML` go through
`callAsyncJavaScript` with the message as a Foundation argument, so the document text and
the export's embedded image data URIs are
never JSON-encoded, interpolated into a script, or parsed as source; the other messages are
JSON-encoded into an `evaluateJavaScript` script. Both carry the same message shape. Keep the protocol in
`BridgeMessage.swift` + `ExportBridgeMessages.swift` (Codable) and `bridge.ts` —
**these must be kept in sync; both sides list message names in the same order with a
`PROTOCOL_VERSION` constant checked at `ready`.**

| Direction | Message | Payload |
|---|---|---|
| JS→Swift | `ready` | `{protocolVersion}` |
| Swift→JS | `render` | `{renderID, version, fileKind, text, baseDir, assetRootID, theme, allowRemoteImages, lineBreaks}` (`lineBreaks` is `standard` or `preserve`, protocol v9); `renderID` is a controller-assigned globally-monotonic stale-drop key (ordered across document switches); `version` is the per-document `DocumentSession.version` used only for `checkboxToggled` round-tripping; `baseDir` is the workspace-root-relative parent directory for the rendered file, or `null` for single-file/root renders |
| JS→Swift | `renderComplete` | `{renderID, version, blockCount}` |
| Swift→JS | `scrollToLine` | `{line, animated}` |
| JS→Swift | `previewScrolled` | `{topVisibleLine}` (only while preview owns scroll) |
| JS→Swift | `linkClicked` | `{href}` |
| JS→Swift | `checkboxToggled` | `{renderID, line, checked, version}` → Swift requires the latest submitted render ID and version, its retained originating `DocumentSession` instance, and the current document/version to match (protocol v7). Retained error DOM keeps its original render ID. |
| Swift→JS | `setTheme` | `{theme}` |
| Swift→JS | `exportHTML` | `{exportID, renderID, phase, documentTitle, resourceOutcomes}`; `phase` is `discovery` or `finalization`. PreviewKit—not JS—supplies typed embed/omit outcomes in the finalization round; a repeated accepted image names its first outcome through `dataURIFrom` instead of repeating the data URI (protocol v8). |
| JS→Swift | `exportHTMLResult` | `{exportID, renderID, state}` where `state.kind` is `resourcesNeeded`, `ready(html)`, or `failed`. `ready` is the shared export-ready barrier and is illegal for MDX stale/error DOM, before finalization, or before fonts/images settle. |

For `checkboxToggled`, Swift counts lines the way the Markdown parser does. Only
LF, CR and CRLF end a line. U+2028, U+2029, U+0085, vertical tab and form feed
remain inside the line. On Mac and iOS, a task may follow several list and quote
markers on one line (`1. > - [ ] task`). Only the task state changes. Text after
the task, including more brackets, stays untouched. An initial BOM is ignored.
An unchecked space or tab and a checked `x` or `X` keep their spelling until
the state changes. `MarkdownEditing.previewCheckboxStateRange` locates the state
character in the full source. A missing marker or an unchanged state leaves
the source and Undo history untouched. On both platforms, the preview sends the requested state
but cancels the browser's default toggle. The checkmark changes when the
updated source renders, so a refused edit leaves the displayed state intact.

On iOS, opening a replacement document from Files while inactive does not
transfer command focus. A valid task tap in the active, visible Preview can
claim focus for the current writable binding without opening the keyboard.
The native editor still validates the edit.

### 7.4 Build

`make preview-bundle`: `npm ci && node build.mjs` → `App/Resources/preview/`. esbuild emits two
classic IIFE scripts: `bundle.js` (everything parsed at start-up, kept under 1 MB by
`test/bundle-budget.test.ts`) and `mermaid.js`, which `src/mermaid-loader.ts` injects on the
first diagram so documents without diagrams never parse Mermaid. Do not switch to ES module
splitting: the page is a file: URL, where module scripts hit CORS. Only the woff2 KaTeX fonts
ship, and the build strips the woff/ttf fallbacks from KaTeX's CSS. Syntax highlighting uses the preview
stylesheet’s Apple system palette and Xcode-inspired light/dark token colors, with dark
function/link/comment colors raised to meet 4.5:1 on code background `#2a2a2c`.
The highlight.js `github.css` theme is no longer bundled. All assets are bundled
locally. No CDN, app must work fully offline. Commit the dist output.

---

## 8. Scroll Sync

Mapping basis: `data-line` attributes emitted by `rehype-source-lines` on every
block-level element.

- **Editor → preview (primary direction):** on editor scroll, compute first visible
  source line (the layout fragment at the visible top edge, not the TextKit viewport
  start, which STTextView extends above the visible area) → `scrollToLine`. JS finds the
  nearest `[data-line]` ≤ line and the next one > line, interpolates between their
  document-relative tops proportionally to line distance → smooth, accurate positioning.
- The preview keeps a line-sorted `[data-line]` anchor list, rebuilt only after DOM
  mutations (`MutationObserver`, with `takeRecords()` for same-turn changes), and
  binary-searches it. `scrollToLine` reads live layout tops for the two bracketing
  anchors only, so resize, image, font or Mermaid reflow can never leave it stale and
  no resize frame re-measures the document. Tops are layout coordinates: `offsetTop`
  summed over offset parents (tables, positioned MDX blocks); unrendered anchors
  (`display: none`, closed `<details>`) are skipped.
- **Preview → editor:** symmetric, using `previewScrolled`. The top-ordered anchor
  list is measured lazily and reused while the two anchors bounding a lookup are still
  where it recorded them; otherwise it is re-measured.
- **Reflow:** the preview remembers the (fractional) source position at its top and
  its actual pixel offset from the mapped anchor. A width change (`ResizeObserver`,
  before paint) adjusts scrolling only when that anchor's layout top changes and
  the browser has not already placed it at the target. Width notifications without
  anchor reflow leave scroll position and ownership untouched. The pixel offset
  survives repeated resizes without accumulating scroll-coordinate rounding.
- The editor's source-line index is edited in place from `willChangeTextIn`
  (O(log n) per keystroke; a full rebuild walked the 1 MiB storage on every selection
  change), with a length check and a change-notification fallback that rebuild in bulk.
- **Loop prevention:** a `scrollOwner` token (`editor` | `preview` | `none`) with 100 ms
  decay (a deadline timestamp, not a timer per event); messages from the non-owner are
  dropped.
- Editor viewport traffic carries no completion: one `scrollToLine` is in flight and only
  the newest line waits. Document navigation keeps its render barrier and receipt, and
  discards waiting viewport lines so they cannot scroll back over it.
- The "typewriter sync" preference (on by default) turns scroll sync on and off. While
  typing, the preview follows only the editor's visible top line, as on iOS; the caret
  line is not sent. Sending both gave the preview two targets per keystroke, and it showed
  both, one frame apart (`docs/decisions/2026-12-05-preview-follows-editor-viewport.md`).

---

## 9. MDX Support — Scope and Phasing

`.mdx` = Markdown + ESM imports/exports + JSX. Full fidelity requires a JS bundler with
the user's project dependencies — out of scope. Defined behavior:

**Phase 1 (required):**

- Editor: highlight JSX/ESM regions via tsx injection (§6.2). Completion for component
  names from `import` lines.
- Preview: `remark-mdx` parses; custom plugin renders:
  - `mdxjsEsm` (import/export) → collapsed chip row, e.g. `⟨import Button from
    '../components'⟩`, monospace, dimmed.
  - JSX elements → a "component card": bordered box, header = component name + key props
    (stringified, truncated), body = rendered markdown children if any. Lowercase HTML
    elements (`<div>`, `<img>`) render as real HTML through the sanitizer, but inline
    `style`, event-handler attributes, scripts, `srcdoc`, and user-authored SVG are
    stripped or dropped. Sanitization precedes trusted KaTeX generation so generated
    math layout styles survive without allowing user-authored styles.
  - `{expression}` inline → rendered as code chip with the raw expression.
- Parse errors (MDX is stricter than MD): show inline error banner in preview with line
  number; editor keeps last good render below the banner. Never blank the preview while
  typing through transient syntax errors — keep last good DOM and show a subtle
  "stale/error" indicator instead.

**Phase 3+ (optional, not scheduled):** real component rendering via `@mdx-js/mdx`
in-browser compile + user-supplied component map. Requires design for sandboxing — do not
attempt without a Decision Log entry.

---

## 10. Frontmatter Panel

- Detect YAML frontmatter (`---` at the start, optionally after U+FEFF). Parse with `Yams` (SPM). Fence lines
  follow the preview's `remark-frontmatter` gate: the marker, then only spaces or tabs. A
  closed leading `+++` block is TOML: the panel shows it read-only and offers no Add, since
  adding would insert a second block above it. Preserve a leading U+FEFF in the editor
  buffer when inserting or updating frontmatter.
- Inspector form (right column, ⌃⌘I, Frontmatter section): key/value editing with
  type-aware controls (string, date picker for `date`, tag token field for `tags`, toggle
  for `draft`).
- Edits write back into the source text (panel ↔ text always derived from the document;
  the text is the single source of truth). The Inspector applies an edit to the current
  session text and shows it in the panel immediately. Editor typing reaches the panel
  after a 150 ms pause, and the Yams parse reruns only when the frontmatter block itself
  changed. The session announces an Inspector edit when the latest count finishes, even
  if typing replaced the pending count. Changed counts provide that update themselves.
  With equal counts the session sends it explicitly. Typing alone requests no extra update.
- Malformed YAML → panel shows raw text + error, never crashes, never rewrites what it
  cannot parse.
- String and string-list form writes use explicitly quoted YAML scalars with serializer-owned
  escaping, preserving literal contents and string types through parse/writeback.
- A writeback replaces the entry under the source's own key spelling (`"title":` and
  `'title':` included), writes a `date` plain only when YAML reads it back as exactly that
  plain scalar and the source had not quoted it, and is re-parsed before it is applied: an
  edit whose block would not load with the same keys and the requested value (a duplicate
  key, a mapping typed into the date field) is refused. Field edits retain YAML comments,
  including inline comments and indented notes on list items. Date and tag controls read
  parsed scalar text. The inspector finds each field's source using the YAML mapping key's
  position, so a continuation line inside a quoted value cannot impersonate a field.
  A change in Unicode spelling refreshes the inspector's saved source even when the two
  strings compare equal. Unsupported mapping keys leave the raw YAML available for editing.
  Comment positions follow LibYAML's Unicode line breaks, and edits
  preserve the source around the changed field (see `docs/decisions/2026-11-18-yaml-comment-scanner.md`).

---

## 11. Theming & Settings

- **Editor themes:** five built-ins (`standard`, `graphite`, and the glass themes `glacier-glass`,
  `dusk-glass`, `frosted-glass`) plus imported color themes.
  Settings › Editor imports a JSON file (`NSOpenPanel`) and copies the validated bytes
  into the sandbox container at `Application Support/Plainsong/Themes/<id>.json`. No
  bookmark is kept. Re-importing an id asks before replacing that copy. Reveal in Finder
  and Remove act on the copy; Remove moves it to the Trash. Schema v1 is colors only
  (`#RRGGBB` or `#RRGGBBAA`, 64 KiB, closed keys): an unknown field rejects the whole
  file, and a missing slot inherits the built-in. Names are trimmed, NFC-normalized,
  at most 128 Unicode scalars, and cannot contain control, format, or line-break
  characters or start with a combining mark. A name must contain at least one scalar
  other than whitespace, a default-ignorable character, or the braille blank.
  Imported themes are in their own picker section. The picker shows `name (id)` when
  a name matches a built-in or another imported theme. `text`, `caret`, and
  `background` must be opaque. While Increase
  Contrast is on, the editor uses the built-in colors. An unreadable selected theme
  falls back to Plainsong for that launch with a non-modal notice and keeps the stored id.
  Switching themes recolors the open editor without reloading the document. Fonts, user
  CSS, and Mermaid colors from tokens stay deferred. The design is
  `docs/custom-themes-design.md`; preview tokens in the same file are validated and
  stored but not applied until the `setThemeTokens` bridge.
- **Glass themes** (Glacier Glass, Dusk Glass, Frosted Glass;
  `docs/decisions/2026-12-04-glass-themes.md`): frosted glass with film grain over a blur
  of what is behind the window (`NSVisualEffectView`, `.behindWindow`, `.hudWindow`,
  always active). Glacier adds slowly drifting cool light under the glass, Dusk warm light,
  Frosted none. Their syntax themes have a clear background;
  `PlainsongPreferences.themeBackdrop` puts EditorKit's `GlassBackdropView` behind the whole
  document column and under the toolbar, and switching between glass themes recolors it
  in place. A blur limit layer (a gray composited with the window server's darken or
  lighten blend, as the material bounds its own tone) clips what shows through to at most
  0.28 gray in dark glass and at least 0.75 in light glass, so the text stays readable
  over any window or wallpaper. The light moves through repeating Core Animation
  animations with one discrete frame every 100 ms. Glass windows reuse the grain image
  and standard animation definitions. The window server presents the light and holds its
  current frame while the app is inactive or the window is hidden. Reduce Motion shows a
  still frame, Reduce Transparency a solid veil without blur, light or grain, and Increase
  Contrast no backdrop with the standard colors. Every text color keeps 4.5:1 against the
  rendered glass, with its grain averaged, over anything the limit lets through, and 3:1
  under the strongest grain speck (`GlassContrastTests`); a palette, grain or limit change
  must keep that test passing.
- **App appearance:** System / Light / Dark (`AppAppearance`, default System).
  `AppAppearanceController` sets `NSApp.appearance` (nil, `.aqua`, `.darkAqua`) when the
  scene binds it and again in `applicationWillFinishLaunching`, so the first window opens
  in the saved appearance, and on every change. Windows, Settings, the editor's dynamic
  colors, and the preview's `prefers-color-scheme` follow it; hosted tests do not bind
  it. Plainsong and Graphite resolve code and frontmatter backgrounds at draw time,
  so switching appearance recolors existing highlights without a new highlight pass.
  Settings › General and View › Appearance edit it; View › Editor Theme lists the
  same choices as the Editor picker. `ThemeMenus` and `LineBreakMenu` are the only menu
  views that observe `PlainsongPreferences`.
- **Preview themes:** bundled CSS variables for automatic/light/dark preview themes, paired
  with the editor settings bridge. Automatic (stored as `system`) follows the app
  appearance; export freezes it from `NSApp.effectiveAppearance`. User CSS overrides are
  deferred until a separate sanitizer/design exists. While a glass theme shows its
  backdrop, the live preview is sent that theme's id instead (`livePreviewTheme`): a
  transparent page in the editor's colors that follows the appearance. A macOS
  `WKWebView` paints its own base background (white, or `#1e1e1e` under a dark
  `color-scheme`) behind every page and has no public switch for it, so PreviewKit turns
  it off for those themes alone through WebKit's `drawsBackground` key,
  after checking WebKit still answers it (`PreviewPlatform.setDrawsBaseBackground`).
  Without the key the page stays opaque and readable. Export and Print keep reading the
  Preview setting.
- **Line breaks** (`docs/decisions/2026-12-06-preview-line-breaks.md`): Settings › Preview ›
  Line breaks and Format ▸ Line Breaks choose how a single line ending inside a paragraph
  shows: Standard Markdown (default; CommonMark's soft break, a space) or Preserve Single
  Line Breaks (a line break, as on GitHub comments). It is display only: the source, the
  source editor and WYSIWYG, which always shows the source's lines as Typora's editing view
  does, never change. It reaches the live preview (`PreviewController.setLineBreaks`, then
  a new render) and is frozen into HTML export, PDF export and Print at invocation, like
  the theme. iOS always sends `standard`. Converting the source's line breaks is the
  separate set of Format ▸ Line Breaks conversion commands (§6.3).
- **Settings window (SwiftUI `Settings` scene):** General (appearance, default folder, autosave
  interval; when updates are enabled, automatic checks, automatic download and install,
  and beta updates), Editor (font, size, line numbers, typewriter sync), Preview (theme,
  allow remote images, line breaks), Files (image-paste asset folder pattern, default extension
  `.md`/`.mdx`). Plainsong > Check for Updates… and those update toggles stay hidden
  while `PLAINSONG_UPDATES_ENABLED` is NO. When updates are enabled, the automatic
  download toggle is disabled, and that preference is turned off, while automatic
  checks are off.

---

## 12. Performance Requirements

| Metric | Budget |
|---|---|
| Keystroke → screen (typing latency) | < 16 ms (never block main thread on parse) |
| Highlight update after edit | < 50 ms visible range, async |
| Preview update (debounced) | render < 100 ms for 100 KB doc; debounce 150 ms |
| File open (500 KB md) | < 300 ms to first paint, highlight may stream in |
| Memory (app host RSS) | < 400 MB in the Plainsong host process with 8 warm sessions + 2 settled live WKWebViews |

The 500 KB first-paint budget includes opening the editable document with counts pending.
The opening probe also checks that typing immediately and switching documents preserve the
edited source and eventually publish its counts.

Techniques: on the edit path tree-sitter parses, off the main thread, only the visible
range expanded to whole lines plus fence and front-matter context, fresh each time (no
incremental `InputEdit` tree reuse); visible-range-first highlighting, a line-number gutter
that draws only the visible viewport fragments from an incrementally edited line index,
segment-cached preview renders, morphdom patching, render-version dropping, LRU sessions,
and bounded success-only Mermaid memoization by exact fence source + Mermaid-fence ordinal
within a theme generation. The ordinal prevents duplicate Mermaid-generated SVG IDs when equal
source appears more than once; inserting or removing a fence intentionally invalidates
shifted following ordinals. While a changed diagram renders, morphdom keeps its prior
SVG children only as non-authoritative pending content, avoiding a temporary collapse.
**Any PR that regresses typing latency is rejected regardless of features.** Add a
`PerformanceTests` target with a large fixture (`Fixtures/large-1mb.md`).

Editor main-thread rules (profiled 2026-10-18; evidence in `docs/perf-log.md`): no
O(document) work per keystroke on the main thread except for the native source copy.
SwiftUI can normalize an entire bridged string when comparing values. Publish native UTF-8
while keeping the original bridged text for unpaired surrogates. For large macOS documents,
`EditorNativeSourceCache` applies one processed, bounded character edit to the last native
copy of the same storage. Swift can still copy its underlying buffer. Ambiguous edits, large
ranges and invalid boundaries use the full `ExactSourceText.nativeCopy` path. Repeated
reads of the same observed storage reuse the snapshot until a character edit or an
open edit invalidates it. UTF-16 lookup starts at the nearer end of the prior source.
See the [Release comparison of the three editor changes](docs/perf/2026-12-14-editor-ablation.md),
the [continuous typing measurements](docs/perf/2026-12-12-continuous-typing.md) and the
[original copy measurements](docs/perf/2026-11-18-keystroke-native-copy.md).
Edit derived indexes in place. Release TextKit 2's cached text elements below the viewport once scrolling
settles (`EditorTextElementCacheTrimmer`): each edit rewrites the range of every cached
element after it, so typing above a once-viewed document end cost ~50 ms per keystroke.
Admit each chunk against the real live viewport and selected paragraphs immediately
before its attribute edit; a captured range is only a candidate. Keep their prefetch
protection while releasing safe ranges around an offscreen selection. Selection-only
changes reschedule trimming without republishing an unchanged viewport.
The synchronous typing gates do not see SwiftUI, layout or display work a keystroke
schedules; typing with the preview visible is measured by the opt-in hosted
busy-slice probe (`MainThreadStallHostedTests`, `TEST_RUNNER_PLAINSONG_RUN_SCROLL_PROBE=1`).
In the inactive M1 Pro test host, low-fault 1 MiB keystrokes had median handler times
of 5 ms on performance cores and 16 ms on efficiency cores. Capture per-core cycles
with the default timing probe and investigate compression in separate memory runs.
The earlier E9 bursts lack these counters and their after-idle overruns remain open
(`docs/perf/2026-11-28-idle-first-keystroke.md`).

M5 planning note: the highlight budget is accepted only from visible-range-first
highlighting instrumentation, not from the historical 250 KB full-document inline
parsing cutoff. The memory budget is scoped to deterministic app host-process RSS.
OS-managed WebKit helper processes should be recorded as diagnostic/informational
data because helper reuse and process-pool ownership vary across runs and CI hosts.

iOS device numbers come from the in-app Performance Probe (Settings, five taps on the
Version row; `docs/ios/performance-probe.md`). It reports the app's side of a keystroke
(insert, run loop commit, next display refresh), the visible highlight, and the preview
render without its debounce, with raw samples as JSON. Its commit time alone does not
close the keystroke-to-screen budget, and it does not exercise marked text.

Record a new measurement as `docs/perf/YYYY-MM-DD-<slug>.md`, one file per entry.
`docs/perf-log.md` is the archive and takes no new sections; its header has the file
format. The 2026-10-18 profile above, and every earlier budget, stay in that archive.
`Scripts/editor_find_f2_evidence_tests` still reads the F2 trust-root rows there.

---

## 13. Phase 2 — Typora-Style WYSIWYG (Experimental; gates in `docs/wysiwyg-release-checklist.md`)

Approach: stay on TextKit 2 (no contentEditable). The source text remains the model; the
editor *folds* markdown tokens via rendering, not text mutation:

- Parse → for each inline/block node, when the selection/cursor is **outside** the node,
  apply "rendered" presentation: hide delimiter tokens (zero-width via TextKit 2 layout
  fragment customization or attribute folding), apply real styles (heading size, bold,
  italic), replace image links with `NSTextAttachment` thumbnails, render fences with a
  framed code block (custom `NSTextLayoutFragment`).
- A projected U+200B that ends a line (fold or image padding) lays out at x = 0, so the
  projection turns it into a 0.01 pt space with a negative kern that cancels its advance.
  The content before it keeps its segment, caret and IME rects (`WYSIWYGLineEndHangingSpace`).
- An image's line is reserved by a run-local font as tall as its canvas; the attachment
  hangs from that font's descender so it fills the line. STTextView paints each line raised
  by half the height its line-height multiple adds, and highlighting strips the paragraph
  style that layout would apply, so a projected paragraph holding an image carries no
  multiple (`lineHeightMultiple = 0`, which STTextView reads as 1). Together these keep a
  thumbnail or missing-file placeholder inside its own line instead of over the lines above
  it. Text beside an inline image sits on the line's baseline, about 18% of the canvas
  height above the image's bottom edge, not on it as in Typora.
- When the cursor enters a node's range → reveal raw markdown for that node only
  (Typora's behavior).
- Tables in WYSIWYG: the paragraph projection turns cell-starting pipes into `\t` with
  per-row left tab stops, hides other structure, and collapses the delimiter row; cells edit
  in place and structural edits reveal the whole table (`docs/table-wysiwyg-gates.md`). T0
  and T1 passed; tables stay raw with the table helper (§6.3) until T2–T11 pass. Mermaid stays raw.
- Undo, IME composition (Chinese input!), and selection across folded tokens are the risk
  areas — write exploratory tests early. **IME correctness is non-negotiable: test with
  Traditional Chinese Zhuyin marked text at every change.** Pinyin is not tested
  (`docs/decisions/2026-11-17-zhuyin-only-ime-testing.md`).
- Experimental single Replace edits raw UTF-16 source only. When the current match is
  not the selection, the action only selects it and synchronously removes any image
  marker over it; folded owners reveal later through the existing debounced
  selection-driven reparse. An action whose selection already is the match (even the
  first, e.g. after Find selected it) commits only if the last applied presentation at
  the current revision shows each overlapping owner revealed, no folded attribute over
  the match or those owners' own delimiter/link chrome, and no image marker over the
  match or an overlapping image; untouched nested constructs may stay folded. Otherwise
  it refuses with zero effect (`wysiwygRangeNotRevealed`). Normal off-main reparse
  restores presentation after the write and native Undo/Redo. Replace All prepares
  a minimal raw enclosing slice off-main, suspends folds/image presentation once,
  and commits in one synchronous authorized native insertion. Failed batch writes
  reset presentation caches and request one fresh derivation; real-IME and full
  performance acceptance remain open.
- The two-pane mode remains available behind a toggle forever (⌘⇧P cycles: source+preview
  / source only / WYSIWYG once it ships; the toolbar layout picker selects a mode directly).

---

## 14. Roadmap & Milestones (Phase 1)

Phase 1 milestones were delivered in order and are all accepted; each lists the criteria it passed.

### M0 — Scaffold
- XcodeGen `project.yml`, app target + 4 local SPM packages, Makefile, CI workflow,
  SwiftFormat/SwiftLint configs, this file.
- ✅ Accept: `make generate && make build` succeeds; empty window launches; `swift test`
  runs (even with 0 tests); CI green.

### M1 — Editor core
- STTextView wrapped, open/save single `.md` (sandbox + UTIs), autosave, dirty indicator,
  undo/redo, line numbers, word/char count in status bar.
- Temporary regex-based source styling is allowed only as a bridge to parser-backed
  highlighting; it must be debounced and must not synchronously re-highlight every
  keystroke. Documents above `MarkdownEditorView.maxComputedHighlightLength`
  (~200 KB UTF-8) enter large-document mode: bridge styling and the line-number
  gutter are disabled to keep typing latency flat; M1.5 removes this limit.
- ✅ Accept: open/save `Fixtures/kitchen-sink.md`; type at top of `large-1mb.md` with
  no visible lag from the fallback styling path; quit & relaunch restores last file.

### M1.5 — Parser-backed highlighting
- Neon + tree-sitter markdown highlighting incl. frontmatter-yaml and fence injections.
- ✅ Accept: open `Fixtures/kitchen-sink.md`, all constructs highlighted from the parser
  tree; type at top of `large-1mb.md` with no visible lag; fallback regex highlighter is
  removed or left only as an explicitly disabled emergency path.

### M2 — Live preview
- WKWebView + bundled pipeline (md only), bridge protocol, debounced incremental render,
  asset:// images, link handling, checkbox writeback, scroll sync both directions,
  KaTeX + mermaid + highlight.js working offline.
- Preview pane toggle: ⌘⇧P (and a toolbar button) switches between source-only and a
  side-by-side fully rendered pane ("Warp-style" final-render view, owner-requested).
  The chosen layout persists across relaunch.
- ✅ Accept: kitchen-sink renders correctly offline; ⌘⇧P shows/hides the rendered pane
  with the layout restored on relaunch; scroll sync drift < 1 viewport on a 10k-line
  doc; toggling a checkbox in preview edits the source line.
- Known M2 limitation: in single-file mode under the app sandbox, the app only receives
  a security-scoped grant for the selected Markdown file. Sibling `asset://` images may
  fail until M3's folder workspace grants directory scope.

### M3 — Workspace
- Folder open, sidebar file tree (create/rename/delete/move, drag), FSEvents reconcile,
  LRU sessions, external-change banner, recents menu, security-scoped bookmark restore.
- ✅ Accept: edit files in Finder/git while app open — tree and open file stay correct;
  no bookmark prompts on relaunch.

### M4 — Authoring features
- Completion engine (all contexts in §6.5), editing behaviors (§6.3), formatting
  commands + menu (§6.4), smart paste/drag of images, frontmatter panel, table helper.
- M4 landed across review-sized PRs: editing behaviors, formatting commands, completion
  engine, frontmatter panel, smart paste, drag-in image handling, and table helper.
- ✅ Accept: unit tests cover every completion context and list/table behavior; manual
  script `docs/m4-checklist.md` passes.

### M5 — MDX + polish
- `.mdx` end-to-end: UTI, tsx-injection highlighting, mdx pipeline with placeholder
  components, error banner; themes + settings window; app icon; performance pass
  against §12 budgets.
- Current status: MDX preview, TSX highlighting, icon/accent, §12 performance
  measurements, PR #24/#27 security hardening, and PR #26 Settings/themes have landed.
  The 2026-06-25 final sweeps fixed scroll sync, launch/Open Recent, MDX error liveness,
  and live MDX completion-popup checklist blockers; M5 is **accepted** because
  `docs/m5-checklist.md` now passes.
- ✅ Accept: open a real Astro/Next.js content folder; every `.mdx` post renders without
  blanking; all §12 budgets measured and recorded in `docs/perf-log.md`.

**Phase 2 = WYSIWYG (§13). Phase 3:** shipped so far are export (HTML, PDF, Print;
`docs/export-gates.md`), workspace search (`docs/workspace-search-plan.md`), document
Find and Replace, editor color theme import, and Save As. Independent windows are in
progress (`docs/window-state-gates.md` §10); native window tabs follow them. Publish
integrations and real MDX component rendering are not scheduled. The independent iOS lane follows `docs/ios/contracts.md`: iOS 26+,
source plus preview, Files/iCloud in-place access, native UIKit editor and UIDocument
persistence. The first C0 PR owns declarations/scaffolds only; 02/03 perform shared
core extraction, 13 retains contracts/composition, and 12 receives global build
manifests after the recorded C0 transfer. iOS-only packages stay out of Mac `make test`.

The iOS acceptance review uses a separate aggregate of the published lane heads;
fix commits preserve the frozen declarations and unavailable C0 composition. Shared
package dependency inventory tests pin SyntaxKit's two existing parser dependencies
and WorkspaceKit's WorkspaceCore path after extraction. A successful test action must
report executed named cases; skip, empty results, lock admission timeout, and simulator
installation failure remain distinct. Real PreviewKit tests load byte-verified resources
inside the test container with the original CSP, bounded JavaScript replies, and cleanup
registered before the first await. M0 device and re-signed IPA installation gates stay
open until owner evidence is recorded. The current review receipt and next-agent
handoff live in `docs/ios/evidence/review-20261013/README.md`; an aggregate compilation
and a portable Mac logic run do not close native or owner acceptance.

Lane 12 owns the separate `IOSPreview` / `make ios-preview` entry. Its dedicated
SwiftUI app host links system frameworks only; PreviewKit and MarkdownCore are
linked in the unit-test bundle, avoiding duplicate package classes in the host.
Admission must prove a built app-hosted Mach-O unit-test bundle. The full suite
retains all original 94 cases and rejects skips; a separate first-controller run
loads the production-default app-bundled index after byte parity checks. Keep the
8-second ready and 2-second JavaScript limits. `PreviewKit-Package` remains the
hostless package diagnostic, not the iOS app-host acceptance entry. This test
scaffold does not install providers or authorize production composition before M0.

---

## 15. Build, Run, Tooling

```sh
make bootstrap        # brew install xcodegen swiftformat swiftlint node; npm ci (preview-src)
make generate         # Scripts/generate-project.sh: xcodegen generate, then installs the committed Package.resolved (run after editing project.yml)
make preview-bundle   # build preview-src → App/Resources/preview/ (commit the output)
make build            # xcodebuild -scheme Plainsong build
make test-plan        # preview checks for staged, unstaged and untracked changes
make test-changed     # run the selected checks once
make test-watch       # run on save until Ctrl-C, with optional TEST_FILE or TEST_BASE
make diff-check       # check committed, staged, unstaged and untracked whitespace
make test             # test-packages (swift test) + test-hosted (xcodebuild test) + test-preview (npm test)
make test-parallel           # the full suite with two concurrent package test lanes
make test-packages-parallel  # the package stage alone, including tooling and both signed probes
make test-fast        # run the selected checks, or TEST_METHOD=Bundle/Class/method
make test-method TEST_METHOD=Bundle/Class/method  # run one hosted XCTest method
make verify           # lint + iOS tooling + full Mac tests + preview checks + diff check
make test-hosted XCODE_TEST_TARGETS=PlainsongTests  # one hosted bundle subset
make test-packages TEST_PACKAGES_JOBS=3 SHARED_PACKAGE_BUILD=1  # CI's single workspace build and three test lanes
make release          # DMG pipeline (Scripts/release.sh); PLAINSONG_UNSIGNED=1 for the alpha path
make test-preview-typecheck  # preview TypeScript check
make format           # swiftformat . && swiftlint --fix
```

- The [local edit loop](docs/local-testing.md) selects the owning suite for source
  edits and can focus individual XCTest classes or Vitest files. `TEST_FILE`
  overrides the diff. `TEST_BASE` adds branch commits since the merge base.
  The watcher collects saves while waiting for the shared Mac lock. It runs
  preview and iOS tooling outside that lock and retries failed groups separately.
  Only `IOSAcceptanceTests/UI/` selects simulator acceptance. Other files in
  `IOSAcceptanceTests/` select the Mac `ios-acceptance-components` runner.
  These checks provide early feedback. Keep the complete `make test` run in §17.
  Full Mac runs, XCUITest and simulator runs require a manual invocation.
  Local hosted runs reject inherited CI shard variables, including
  `XCODE_TEST_TARGETS`, unless a focused target is supplied explicitly on the
  command line. `make diff-check` checks committed changes against `DIFF_BASE`,
  the index, the working tree and untracked files while excluding the generated
  preview bundle's literal tab data.
- CI installs **SwiftFormat 0.64.7** and **SwiftLint 0.65.1** as SHA-256-verified Linux
  release binaries in the Ubuntu `lint` job (`.github/workflows/ci.yml`, mirrored by
  `SWIFTFORMAT_VERSION` and `SWIFTLINT_VERSION` in the Makefile), not via Homebrew, so lint
  results cannot drift with the runner image. Local `make lint`/`make format` run the same
  pinned SwiftFormat release: an exact-match swiftformat on PATH is used as-is, otherwise
  `make` downloads the SHA-256-verified binary once into `.tools/` (gitignored), so the
  Homebrew version no longer affects lint results
  (`docs/decisions/2026-11-28-swiftformat-0.64.7.md`). SwiftLint stays on Homebrew locally
  and only warns on drift. Bumping a pin means updating the version + SHA-256 in `ci.yml`,
  the Makefile constants, and reformatting the tree in the same PR if rule behavior
  changed. `make check-preview-layering` runs on macOS because it needs xcodegen.
- CI builds the hosted test bundles once (`make test-hosted-build`) and four shards run
  those products (`make test-hosted-shard`). A shard that names a class also skips it in
  its bundle's catch-all shard, so a new or renamed class still runs. `make test` is unchanged.
- Pull requests cancel their older run and run the four shards at once. Every
  non-documentation push on `main` runs in full, never cancelled or queued out, and seeds the caches pull
  requests restore. At startup `packages`, `hosted-build` and `appcast` can use three
  of the account's five macOS slots. Two full runs starting together can queue then.
  After the build, `main` admits two hosted shards at a time, which can overlap
  `packages`. A dispatch can reproduce this with `main_pacing`, or request one
  shard at a time with `serial_hosted`.
  A prose-only PR or main push runs the classifier and required aggregate check.
  The classifier compares both ends of the entire push. Evidence, the performance
  log, third-party licenses and build inputs run the full suite, including the
  four Ubuntu CodeQL languages. Every PR, prose-only included, also runs the
  change contracts (`Scripts/ci/change_contracts.py`) and the release performance
  table check in `changes`.
  The macOS appcast self-test runs separately from compilation with the binary
  tools in the locked Sparkle manifest.
- The preview CI job verifies every pinned acceptance resource against the committed
  bytes before installing preview dependencies. Regenerated resources must update
  `IOSAcceptanceTests/Resources/acceptance-resource-manifest.txt` in the same PR.
- CI sets `SHARED_PACKAGE_BUILD=1` to build all six packages' declared products,
  regular targets, executable targets and tests in one Xcode workspace. If an
  unrelated product shadows a target name, SwiftPM builds that target separately.
  Three lanes run the resulting bundles with `test-without-building`. Package
  diagnostics accept the same opt-in variables and measurement parameters as standalone `swift test`.
  Both signed probes link the workspace products. Running WorkspaceKit in a lane
  satisfies the export probe's filtered XCTest prerequisite. `PACKAGE_TEST_OUTPUT`
  selects an alternate build directory, e.g. under `/private/tmp`.
- The default local `make test-packages` builds every package's tests one package at a time
  (`swift build --build-tests`, each build using all cores), then runs the test lanes
  the Makefile lists in `TEST_LANES`, through `Scripts/run-test-lanes.py`, and finally
  runs `test-packages-sandbox` serially. Each lane's `package-test-%` runs
  `swift test --skip-build` so `swift test` executes the products built in the build
  phase and skips the `Building for debugging...` phase where `swift-package` segfaulted
  on CI (running three `swift build`s at once also hit that `build-delegate` segfault,
  which is why builds run one at a time). Running `test-packages-sandbox` after the
  lanes finish keeps its `swift build`/`swift test`/`swiftc` invocations from compiling
  alongside timed package tests in other lanes while reusing `WorkspaceKit`'s `.build`.
  When running a single package manually, run `make package-build-<name>` before
  `make package-test-<name>` so the test binary includes the current sources.
  `TEST_PACKAGES_JOBS` is how many test lanes run at once. The default is 1: in
  order, with live output, stopping at the first failure. With any job count, cancellation
  or a runner error signals each active lane's session and reaps its `make` process.
  The runner sends `SIGTERM` once to each process group it discovers, including groups
  first seen during the grace period. All groups share the original deadline, even if
  `make` exits first. If `ps` cannot enumerate the session at the deadline, the runner
  signals the known groups and reports incomplete cleanup on stderr with the session ID.
  CI's `packages` job passes 3, one per runner core. Above 1 each lane's log is printed
  whole when the lane ends, a failure lets the other lanes finish, and failed lanes'
  logs come last. On cancellation the runner prints already-failed and running lanes' logs.
  Wall-clock budgets that fail a test off CI are then measured while other lanes run, which
  is why 1 is the default. For a faster local run, `make test-parallel` and
  `make test-packages-parallel` set the lane count to 2 on the corresponding
  targets. A command-line `TEST_PACKAGES_JOBS` still takes precedence. Both
  support `SHARED_PACKAGE_BUILD=1`. Only package test lanes overlap. Builds,
  signed sandbox probes and the remaining stages keep their usual order.
  Use plain `make test` for a quiet timing check if a budget fails under load.
  A new package needs a `package-test-<name>` step in one lane
  (and `test-packages-tooling` must appear in one lane). `test-packages` checks these
  requirements before building the packages.
- The local edit loop is `make test-changed`. It selects the owning package, hosted
  test bundle, preview tests, tooling entry point or iOS entry point from the Git
  changes, and accepts `TEST_FILE` or `TEST_BASE` for a narrower or branch-wide
  selection. `make test-plan` prints the selection without running it, while
  `make test-watch` repeats automatic checks after saves. `make test-fast` keeps the
  same selector and accepts `TEST_METHOD=Bundle/Class/method` for one hosted XCTest
  method. A changed hosted test file is narrowed to its XCTest classes, never to
  single methods, while shared helpers select the whole test bundle.
  `make test-method` validates and forwards that exact identifier to Xcode.
  `make test-parallel` and `make test-packages-parallel` set the package lane count
  to 2 for faster local feedback. A command-line `TEST_PACKAGES_JOBS` still takes
  precedence. Only package test lanes overlap. Builds, signed probes, hosted tests
  and preview tests keep their normal ordering. Use plain `make test` for timing
  checks that need the default single lane.
  Hosted local runs reuse incremental XcodeGen project generation. The watcher
  remembers completed steps after a failure, so a later save reruns failed or newly
  affected steps and leaves unrelated successful steps alone. The review command is
  `make verify`, which runs lint, iOS tooling tests, the full Mac `make test`, preview
  TypeScript typechecking, the committed preview bundle check and `git diff --check`.
  iOS simulator and device gates remain explicit `ios-*` commands because they
  require an installed destination or owner-operated hardware.
- Xcode 16+. `.xcodeproj` is generated — **never hand-edit, never commit pbxproj
  conflicts; edit `project.yml`.**
  On a clean `make build`, the generator creates the app plists and entitlements
  before XcodeGen records its inputs. The next unchanged build reuses the project.
  A missing or empty project file, workspace file, or shared scheme triggers regeneration.
- Code signing: "Sign to Run Locally" for dev; hardened runtime + notarization scripted
  later (Phase 3, direct distribution first, App Store optional).
- Update feed (`docs/auto-update-plan.md` §3.4): on a tag run `release.yml` passes the
  `SPARKLE_ED_PRIVATE_KEY` secret, on standard input only, to `Scripts/make-appcast.sh`,
  which adds the new DMG to the published `appcast.xml` and signs it. The feed is
  attached to the draft release. The owner publishes the release and then runs the
  **Publish appcast** workflow, which copies the feed to `gh-pages` and holds no key.
  The workflow also checks the public HTTPS response against the committed bytes,
  including on a no-change retry. `python3 Scripts/ci/check_public_appcast.py` runs
  the read-only remote check. The isolated updater probe keeps one loopback listener
  from port selection through all samples, with a separate request log per process.
  Reused products require their saved port before launch (`docs/auto-update-plan.md` §5.1).
  No workflow with a `pull_request` trigger may read that secret. Without it, or
  without a `SUPublicEDKey` in the app, the tag job builds no feed, and fails if the
  build has updates on. The script fails if the new download comes out unsigned (the
  secret does not match the app's key). The publish check compares the newest build per
  channel, so publish each release's feed before pushing the next tag. `make test-appcast` runs
  the script's self-test with a throwaway key.
- Release versions: `Scripts/release-version.sh` gives `Scripts/release.sh` its marketing
  version. An explicit `PLAINSONG_MARKETING_VERSION` wins; otherwise a tag (`PLAINSONG_RELEASE_TAG`,
  or `GITHUB_REF_NAME` on a tag run) `vX.Y.Z` or `vX.Y.Z-<prerelease>` gives `X.Y.Z`;
  otherwise `0.1.0`, the `project.yml` value. The prerelease suffix stays in the tag, and a
  hyphen in the tag selects Sparkle's beta channel. A malformed tag fails before the build.
  The build number is always `git rev-list --count HEAD`: Sparkle compares it.
- `Scripts/release.sh` re-signs Sparkle innermost first: `Installer.xpc`,
  `Downloader.xpc` (`--preserve-metadata=entitlements`), `Autoupdate`, `Updater.app`,
  and `Sparkle.framework`, then the app. Signing never uses `--deep`. The Developer ID
  path adds `-o runtime --timestamp`. Both paths then run `codesign --verify --strict`
  on each nested item and `codesign --verify --deep --strict` on the finished app
  (verification only). A shipped plist whose `PLAINSONG_UPDATES_ENABLED` is not `NO`
  must have the pinned EdDSA public key (compared as decoded bytes), the expected HTTPS
  feed, `SURequireSignedFeed`, and `SUVerifyUpdateBeforeExtraction`; the script's
  `--self-test` also requires `project.yml` to carry that key and feed. The key check matches Sparkle 2.10.0: trim
  Foundation's whitespace set only, require padding, and reject interior
  whitespace. Non-zero trailing base64 bits are accepted. The feed check strips
  quotes only. CI runs the guard on the Debug Info.plist in
  the `hosted (build)` job.

---

## 16. Testing Strategy

- **MarkdownCore (highest coverage, pure Swift):** completion engine (table-driven tests
  per context), list continuation/renumber, table formatter, sync-map math, frontmatter
  parse/writeback, line-break conversions. Target ≥ 90% on this package. A source rule
  that must match the preview's parser (such as the line-break paragraph scanner) keeps
  each case found by comparing against preview-src's remark pipeline as a regression in
  `LineBreakConversionDifferentialTests`, with the breaks the preview reads recorded.
  After `npm ci` in `preview-src`, run `Scripts/check-line-breaks.sh [seed] [count]`
  from the repository root to compare all three conversions with the installed remark
  parsers and check idempotence. The default seed is 358 with 500 random documents
  in addition to fixed regressions. Failures print the seed, input, operation and edits.
- **EditorKit:** behavior tests via programmatic `NSTextView` interaction where feasible;
  IME marked-text regression tests (insert Zhuyin composition, assert no corruption).
- **PreviewKit:** bridge protocol round-trip tests; path-containment tests for
  `asset://` handler (security-critical: `../../` must be rejected).
- **preview-src (vitest):** pipeline snapshot tests for kitchen-sink.md and mdx fixtures;
  `data-line` presence; placeholder rendering of MDX nodes.
- **Fixtures:** `Fixtures/kitchen-sink.md` (every GFM construct + math + mermaid),
  `Fixtures/kitchen-sink.mdx`, `Fixtures/large-1mb.md` (generated, committed),
  `Fixtures/broken-frontmatter.md`, `Fixtures/mdx-syntax-error.mdx`,
  `Fixtures/product-page.mdx`, `Fixtures/perf-100kb.md`,
  `Fixtures/perf-500kb.md`.
- UI tests: minimal smoke (launch, open fixture, type, preview updates). Don't invest in
  brittle full UI automation. Editor Find and Workspace Search check the current
  value, label or selection only when the element exists. If the state is not
  ready, they keep the full existence wait and then wait for the same predicate.
  Keep event receipts, keyboard focus and disappearance checks separate.
- Hosted fixtures: `makeWorkspaceFixture(files:)` waits for FSEvents to record the
  fixture's own writes (`WorkspaceFixtureEventSettle`) so the watcher started by opening
  the workspace cannot receive them. A test that writes more files before it opens the
  workspace calls `settleFixtureFileSystemEvents(at:)` after its last write.

---

## 17. Collaboration Rules for LLM Agents

1. **Read agent.md first.** If your task conflicts with it, stop and surface the conflict
   instead of silently diverging.
2. **Scope:** one gate or goal per PR; don't start the next gate's work inside the current one.
3. **Layering is law:** App → {EditorKit, PreviewKit, WorkspaceKit} → MarkdownCore.
   Lower layers never import higher ones; MarkdownCore imports no UI frameworks.
4. **Edit `project.yml`, never `.xcodeproj`.** Run `make generate` after.
   After a dependency change also resolve
   (`xcodebuild -resolvePackageDependencies -project Plainsong.xcodeproj -scheme Plainsong`)
   and copy the generated project's `Package.resolved` back to the repository root in the
   same commit; builds pass `-onlyUsePackageVersionsFromResolvedFile`
   (`docs/decisions/2026-11-21-pinned-build-inputs.md`).
5. **Bridge changes:** any change to `BridgeMessage.swift` requires the mirrored change in
   `bridge.ts`, a `PROTOCOL_VERSION` bump, and `make preview-bundle` in the same commit.
   The pull-request change contract rejects a Swift bridge change when the committed
   `App/Resources/preview/bundle.js` was not regenerated.
6. **Tests accompany logic.** New MarkdownCore/pipeline logic without tests is incomplete.
   Run `make test` and `make format` before declaring done.
7. **No new dependencies** (Swift or npm) without a Decision Log entry with rationale and
   alternatives considered.
8. **Performance budgets (§12) are gates**, not suggestions. When touching the edit path,
   state how you verified typing latency. Record the measurement as a new file,
   `docs/perf/YYYY-MM-DD-<slug>.md` (format in the `docs/perf-log.md` header). Do not
   append a section to `docs/perf-log.md`: that shared end made open performance PRs
   conflict, and resolving the conflict forced a full CI run.
9. **Main-thread discipline:** parsing/rendering off main; UI on `@MainActor`. No new
   `DispatchQueue.global` calls.
10. **Naming/style:** Swift API Design Guidelines; SwiftFormat config is authoritative;
    no abbreviations in type names; files ≤ ~400 lines, split by extension/feature.
11. **Commits:** imperative subject, body explains *why*; reference milestone (e.g.
    `Phase 3: add scroll owner arbitration`).
12. **When uncertain about UX,** match Typora's behavior first, macOS HIG second, then ask.
13. **Update documentation:** behavior changes → update relevant § here; architectural
    choices → a new file in `docs/decisions/` (date, decision, why, alternatives; §18).
14. **Branch + PR workflow:** `main` is protected. Do all work on a branch named
    `phase<N>-<slug>` (e.g. `phase3-editor-find-bar-ui`) and open a PR against `main`.
    State the branch name when you start. Never push to `main` directly, never force-push,
    and never merge your own PR —
    the maintainer merges (squash) after review and green CI. One milestone (or one
    review-fix batch) per PR.

---

## 18. Decision Log

Add each decision as its own file, `docs/decisions/YYYY-MM-DD-<slug>.md` (decision, why,
alternatives considered), in the same commit as the change. The format and the archive
table of earlier decisions are in [`docs/decision-log.md`](docs/decision-log.md); never
append rows to that table, because a shared last line made every pair of open PRs
conflict. Current rules in §1-§17 are authoritative. Read the log when you need the
rationale behind a rule or are about to revisit a past decision.

---

## 19. Reference Links

- STTextView: https://github.com/krzyzanowskim/STTextView
- Neon: https://github.com/ChimeHQ/Neon
- SwiftTreeSitter: https://github.com/tree-sitter/swift-tree-sitter
- tree-sitter-markdown: https://github.com/tree-sitter-grammars/tree-sitter-markdown
- swift-markdown (export use): https://github.com/swiftlang/swift-markdown
- unified/remark: https://unifiedjs.com · remark-mdx: https://mdxjs.com/packages/remark-mdx/
- Yams (YAML): https://github.com/jpsim/Yams
- XcodeGen: https://github.com/yonaskolb/XcodeGen
- Typora (behavior reference): https://typora.io
