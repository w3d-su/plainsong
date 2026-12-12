# Format ▸ Line Breaks conversions plan, confirm and write inside EditorKit, through Replace All's single authorized insert

The line-break engine (`docs/decisions/2026-12-06-line-break-conversion-engine.md`) plans
edits; this decision is how the menu commands present and apply them. The owner chose
(2026-12-12) the titles Convert Soft Breaks to Hard Breaks…, Convert Hard Breaks to Soft
Breaks… and Convert Soft Breaks to Paragraphs…, a sheet that always opens (also when
nothing would be skipped), and no shortcuts. Typora has no equivalent command, so the menu
and the sheet follow the macOS HIG: an informational alert attached to the window, Convert
as the default button, Cancel on Escape, and an ellipsis on each item because it opens the
sheet.

**The whole flow lives in EditorKit.** The App's only connection to the editor is the
responder chain (it passes no command proxy), so the menu item calls
`EditorCommandDispatcher.performLineBreakConversion(_:)` and the editor's coordinator plans
on its exact installed source, shows the sheet (`EditorLineBreakConversionAlertPresenter`),
and on Convert checks that the installation, revision and exact source are still the ones it
planned on before writing. A reload while the sheet is open therefore refuses instead of
writing a plan made for other text. The sheet's copy is a pure value
(`EditorLineBreakConversionSummary`) so it is tested without presenting anything, and the
presenter can be replaced in tests.

**The write is Replace All's.** `LineBreakConversion.combinedEdit(in:)` is one replacement
from the first edit to the last, the same shape as Replace All's prepared enclosing slice,
so the conversion goes through `performPreflightedTextMutation` and the same
`insertAuthorizedBatch`: one writer activation, one native insert, one Undo group with the
selection restored on Undo and Redo, no Undo step when the App rejects the publication, and
WYSIWYG fold attributes suspended for the write so no projected text enters the source. The
outcome is read from the App's post-write snapshot, not from the fact that the insert ran.

**Delivery follows Replace, not the older Format commands.** The dispatcher takes the editor
on the key window's responder chain (`EditorReplaceCommandDispatcher.keyWindow` and
`responderChainEditor`). A nil-targeted action falls back to the main window when Settings
or a sheet is key; this command opens a sheet on the editor's window, so it must not.

**IME composition is refused at the command boundary.** The brief asked for the items to be
disabled while the editor has marked text. The menu's enablement comes from
`MenuBarSnapshot`, and nothing in the App observes composition per keystroke (Replace reads
it live for the same reason): publishing marked-text changes would rebuild the main menu at
every composition start and end, on the typing path (§12). So the items follow
`hasOpenDocument` like the other Format commands, and the command beeps without a sheet
while there is marked text; Convert re-checks it before writing.

Alternatives: an App-owned SwiftUI sheet fed through a new command proxy (rejected: the App
has no handle on the focused editor, and the plan, the staleness check and the write all
need the coordinator's installed source, so the proxy would carry the whole flow back to
EditorKit anyway); applying the edits one by one inside an Undo group (rejected: one native
change per break publishes and re-highlights per edit, and Replace All already proves the
single-slice write, its Undo and its WYSIWYG handling); a raw `NSTextStorage` replace
(rejected: it bypasses writer activation and publication, so the App's document and the
editor could diverge); skipping the sheet when nothing is skipped (the owner chose to always
show it); observing marked text to disable the items (rejected above).
