# The workspace window has no minimum size of its own

The owner asked (2026-12-07) for the workspace window to resize freely instead of stopping at a
fixed minimum. Until now the window clamped at 780 pt wide on the `HStack` shell (macOS 14–26)
and 841 pt on the macOS 27 split shell, and at 420 pt tall, through both the root view's
`.frame(minWidth:minHeight:)` and `NSWindow.contentMinSize`. Those floors existed so that Source
and Preview always kept 260 pt each (521 pt for Split) beside the widest sidebar
(PR L review, 2026-10-08).

Both window floors are gone. The 260 pt Source and Preview widths remain, but only as the space
the inspector collapses to protect: it still auto-collapses whenever the document column cannot
fit them plus the inspector, and still restores only when the user's intent is Show. Below those
widths, Source and Preview no longer carry child minimums; they share the column evenly and each
pane, like the whole detail column, is clipped, so the jump bar, Find bar and status bar cannot
draw over the sidebar or toolbar in a very small window. Chrome rows (jump bar, notices, Find
bar, status bar) take at most the column's width, so the jump bar's own minimum (about 95 pt)
cannot widen the column's stack and push the panes off-center; its file-type badge stays on one
line. The preview's AppKit host view no longer
reports a 320 × 240 pt intrinsic size, a placeholder from M2: SwiftUI kept the web view at least
that wide inside a narrower pane and centered it, cropping the page's leading edge. The
remaining limits are the ones AppKit and the shells impose themselves: the sidebar column
(220–320 pt in the split view, 256 pt fixed in the `HStack` shell) and the title bar.

Measured on macOS 27 with a re-signed Debug copy in Split, sizing the window through
Accessibility: it now stops at a 256 pt wide frame while the sidebar is shown (the split view
keeps the sidebar at its current width) and at 100 × 104 pt with the sidebar hidden, where the
old floor held it at 841 pt. At 480 × 360 pt Source and Preview split the column evenly. The
hosted tests check that automatic collapse never changes the stored inspector intent.

R17 is unaffected in kind: no size depends on editor or WebKit content, and the detail column
still takes its size from the `GeometryReader`. The removed floors were constants, so removing
them cannot make the window follow child minimums. The launch loop was rerun anyway, since the
detail column changed: 30/30 launches clean (`docs/risk-register.md` R17).

Alternatives considered: a lower constant floor (still a limit the owner did not want); hiding
Preview automatically below Split's width, like the inspector (it would change the layout mode
the user chose without saying so); and keeping the 260 pt pane minimums inside a narrower column
(the panes would be wider than the column holding them).
