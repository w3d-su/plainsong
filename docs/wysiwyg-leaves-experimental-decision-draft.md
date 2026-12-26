# WYSIWYG leaves Experimental and becomes a normal layout choice, on by default

> **Draft, pending the maintainer's sign-off.** Move this file to
> a dated `-wysiwyg-leaves-experimental.md` file under `docs/decisions/` and fill in the dogfood
> evidence before the PR merges. It stays outside `docs/decisions/` until then because CI's
> change contracts require every record there to carry its decision date.

Approval pending. Record the date, maintainer and [signed dogfood record](wysiwyg-dogfood-checklist.md#record)
here when the maintainer approves the promotion.

Why: the [promotion audit](wysiwyg-promotion-audit.md) revisited the release, image and link
gates against `origin/main`
`1428bf1` on 2026-10-24 and again after merging `origin/main` `d9dc9221` on 2026-11-13
(`docs/wysiwyg-promotion-audit.md`,
`docs/perf/2026-11-13-wysiwyg-promotion-gates-after-main-merge.md`,
`docs/perf/2026-11-13-wysiwyg-viewport-gate-leftover-windows.md`), after STTextView 2.4.1, the
typing-path and cache-trimming work, the EditorKit gutter, whole-source resets,
Replace/Find and the iOS move of the fold model into SyntaxKit. That audit added gates for
cache trimming, the production viewport and pointer hits beside the gutter. The
click-layout fix (#214) removed the last known limit: a WYSIWYG click no longer lays
out the whole document. The [December rerun](perf/2026-12-12-wysiwyg-promotion.md) covers
the updated viewport and image layout. Owner Zhuyin results and real writing remain required.

What changes: `Plainsong.settings.experimentalWYSIWYGEnabled` now defaults to `true`, so
WYSIWYG is offered in the `⌘⇧P` cycle (source + preview → source only → WYSIWYG) and the
toolbar layout picker without visiting Settings. The first-launch layout stays source only,
and a persisted layout is restored as before. The Settings switch stays as the kill switch,
relabeled "WYSIWYG mode" without "Experimental"; turning it off, or a mechanism failure,
still falls back to source only without touching text (D.3). The key keeps its name so a
`false` stored by someone who turned the Experimental mode off is kept. The View menu,
toolbar, Settings copy, fallback banner and README drop the Experimental label. Construct
scope (checklist §E) is unchanged.

For release notes: someone who never visited Settings now reaches WYSIWYG with `⌘⇧P`.
From source only, `⌘⇧P` used to go back to source + preview; it now goes to WYSIWYG, and
one more press returns to source + preview. Downgrading to an earlier alpha while WYSIWYG
is the stored layout and the switch was never touched shows that build's fallback banner
and opens source only, because that build defaults the switch off; text is unchanged.

Alternatives: making WYSIWYG the first-launch layout was not chosen: `project-reference.md`
§13 keeps WYSIWYG as one stop in a three-mode cycle with the two-pane mode available
forever, and changing what a new user sees first is a separate product decision the dogfood
can inform (one line in `AppState.restoreLayoutMode`). Removing the Settings switch was
rejected because D.3 requires a kill switch. A new key that ignores old values was rejected
because it would turn WYSIWYG back on for people who had turned it off. Renaming the Swift
identifiers (`experimentalWYSIWYGEnabled`, `isExperimentalWYSIWYGAvailable`) and the
EditorKit `_development*` parameters is left to a follow-up to keep this change small.

Supersedes: the 2026-06-27 archive row "Phase 2 WYSIWYG mode plumbing ships behind an
off-by-default Experimental kill switch" (its off-by-default part), and the "only in the
off-by-default Experimental mode" scope of the 2026-07-06 link-folding and 2026-07-12
image-thumbnail rows, and the "off-by-default Experimental WYSIWYG" premise of
`docs/table-wysiwyg-gates.md` (2026-11-06): its tables, once T0-T11 pass, ship in the
WYSIWYG layout behind the WYSIWYG mode switch, which is now on by default. The owner
re-confirms that premise before T11 is checked.
