# Acceptance Matrix

The M0–M5 rows record the June 2026 milestones. Workspace Search was audited on
2026-08-08, updated on 2026-09-18 and accepted on 2026-10-24. The release table
was refreshed on 2026-12-26 against the [1.0 scope](release-1.0-scope.md).

The milestone definitions are in [project-reference.md §14](../project-reference.md).
Each linked gate document records the evidence required for acceptance.

## Milestone state

| Area | Required acceptance | Evidence / reference | State |
|---|---|---|---|
| M0 scaffold | Generated project builds, CI exists, package tests run | `project.yml`, `Makefile`, CI workflow | Accepted |
| M1 editor core | Open/save, autosave/session restore, dirty indicator, status stats, no large-doc fallback lag | Landed before current M5 work | Accepted |
| M1.5 parser highlighting | Parser-backed Markdown/frontmatter/fence highlighting replaces regex fallback | Landed before current M5 work | Accepted |
| M2 live preview | Offline WKWebView preview, GFM, KaTeX, Mermaid, checkbox writeback, scroll sync, preview toggle | Landed before current M5 work | Accepted |
| M3 workspace | Folder workspace, sidebar, FSEvents, file operations, recents/bookmarks, LRU sessions | PR #2 merged | Accepted |
| M4 authoring | Formatting/editing behaviors, completion, frontmatter, smart paste, image drag/drop, table helper | PR #4, #5, #6, #7 merged | Accepted |
| M5 MDX preview | `.mdx` preview pipeline with non-executed placeholders, error liveness, sanitizer, fixtures | PR #8 merged; PR #24 hardened sanitizer policy | Accepted |
| M5 TSX highlighting | MDX ESM/JSX regions receive TSX injection highlighting | PR #10 merged | Accepted with documented multiline JSX limitation |
| M5 icon/accent | App icon and accent assets exist | PR #11 merged | Accepted as first-pass art; product sign-off still subjective |
| M5 settings/themes | Settings scene and theme preferences from `project-reference.md` §11 / issue #16 | PR #26 added settings, persistence, live editor/preview updates, and remote-image policy | Accepted |
| M5 performance gates | Typing, preview render, file open, visible-range highlight, and host RSS budgets | PR #15, #20, #21, #22, `docs/perf-log.md` | Accepted |
| M5 security hardening | Sanitizer, asset scheme, remote load policy, large image handling tested | PR #24 and PR #27 | Accepted; keep as regression risk |
| M5 CI preview typecheck | CI runs preview TypeScript typecheck and tests | PR #22 | Accepted |
| M5 final editor-input acceptance | Broken-MDX edit/recovery, MDX completion popup tag-context pass, and fenced-code completion suppression | PR #32 and PR #33 | Accepted |
| Phase 2 WYSIWYG design gate | M1-M5 accepted and `docs/wysiwyg-design.md` approved | PR #36 and follow-up design notes | Accepted; superseded by the Experimental mode checklist |
| Phase 2 WYSIWYG Experimental mode | Off-by-default Settings gate, source/source+preview regressions preserved, native gates complete, stable promotion blocked | PR #41-#49 plus 2026-06-27 manual sign-off in `docs/wysiwyg-design.md` §19 and `docs/wysiwyg-release-checklist.md` | Accepted as Experimental/off by default. The D.4 promotion out of Experimental is prepared and pending the owner's dogfood and actual-IME sign-off (`docs/wysiwyg-release-checklist.md` D.4) |
| Phase 3 Workspace Search | In-process Markdown/MDX search, dirty-overlay refresh, exact navigation, keyboard-accessible sidebar, resource/performance bounds, and regression coverage | PR #89/#91/#92/#93, the 2026-09-18 gates `testClickingAResultInAnotherFileSelectsTheExactUTF16MatchAndScrollsItIntoView` and `testProductionDiskReadAndMatchingExecuteOffTheMainActor`, and the 2026-10-24 close-out at `3ae52db`: one serialized `make test` exited 0 with `PlainsongUITests` 31/31 (none skipped), `PlainsongTests` 995/0 failures and WS4B 14/14; `testShortcutRevealsAHiddenSidebarAndFocusesTheQueryField`; dedicated WS4B runs in `docs/perf/2026-10-24-ws4b-recheck.md`; owner physical ⇧⌘F re-run under ABC and Zhuyin, confirmed as residual owner evidence | Accepted — every `docs/workspace-search-plan.md` §7 box is checked; R20 closed. Physical ⇧⌘F stays owner smoke; XCUITest and hosted `NSEvent` input stay synthetic |

## Current release posture

| Release target | Recommendation | Reason |
|---|---|---|
| Local dogfood | Yes | Core editor/workspace/preview features are in place. |
| Public beta (unsigned) | Published | [v0.9.0-beta.1](https://github.com/w3d-su/plainsong/releases/tag/v0.9.0-beta.1) shipped on 2026-11-14 from `1d8449f8` (build 226) with in-app updates enabled. The [feed check](auto-update-plan.md) returned HTTP 200 with matching bytes on 2026-12-24. |
| Public alpha (unsigned) | Superseded | The [release history](release-engineering-plan.md) records alpha.1, alpha.3, alpha.4 and alpha.5. Alpha.2 stayed a draft. Developer ID signing and notarization remain deferred under P1/P2. |
| macOS 1.0 | Open | The [remaining gates](release-1.0-scope.md) include D2 window routing, export, R17, Release performance, installation on a second Mac, WYSIWYG promotion and a real Sparkle update with a dirty document (U-G5). |
| Phase 2 WYSIWYG | Pending D.4 sign-off | The promotion is prepared: WYSIWYG on by default as a layout choice, a stop in the `⌘⇧P` cycle and the toolbar layout picker, with the first-launch layout still source only and the Settings `WYSIWYG mode` switch as the kill switch. It waits for the owner's dogfood and actual-IME sign-off in `docs/wysiwyg-release-checklist.md` D.4; the change that records that sign-off sets this row to Yes. |
| iOS 1.0 | Open | The [device pass](ios/device-pass.md) still requires Files/iCloud, input method, recovery, accessibility and performance evidence. |

## M5 exit checklist

M5 accepted after PR #33 because all items below are true:

- [x] PR #15 merged or superseded by equivalent performance infrastructure.
- [x] Issue #14 closed with measured <50 ms visible-range highlighting.
- [x] Issue #13 closed under the host-process RSS scope decision.
- [x] Settings + themes from `project-reference.md` §11 implemented for issue #16, with custom JSON/user CSS deferred by Decision Log.
- [x] Security hardening PR landed for MDX sanitizer and asset handling; PR #24 closed issue #17 and PR #27 fixed SVG policy drift.
- [x] CI/docs cleanup landed with preview TypeScript typecheck coverage.
- [x] `docs/perf-log.md` filled with environment, commit, fixtures, values, and pass/fail results for the performance gates.
- [x] `docs/m5-checklist.md` passes manually. PR #32 live-verified broken-MDX edit/recovery and added MarkdownCore regression coverage for fenced-code component completion suppression; PR #33 live-verified the imported-component popup in tag context and no popup inside fenced code.
- [x] README, `agent.md`, and planning docs no longer contain stale PR #26/#27 milestone claims.

M5 final status: **Accepted** as of 2026-06-25 after PR #33.
