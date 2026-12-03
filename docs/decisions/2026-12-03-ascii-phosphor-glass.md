# Add ASCII Glass as a built-in animated theme

The editor already had Plainsong, Graphite, and imported color files. A phosphor
glass theme needs a clear text field, a desktop blur, and motion that stays off
the typing path. ASCII Glass is a third built-in id, `ascii-glass`, so an imported
file cannot take that name. Its source colors are phosphor on a clear background.
Increase Contrast replaces that field with an opaque dark palette and leaves the
preview on the saved light, dark, or system appearance.

The backdrop is an `NSVisualEffectView` in behind-window HUD material, plus a
glyph tile, three aurora gradients, scanlines, and a beam. Those layers move
with Core Animation only. Reduce Motion, Low Power Mode, and a hidden window
freeze the current frame. There is no display link and no per-keystroke work.
Export keeps the frozen light or dark preview theme.

The Themes menu lists the built-ins, imported themes, and Animate Background.
Settings keeps the same controls. While ASCII Glass is showing, the preview
page is transparent and uses the phosphor palette, and the Preview appearance
picker waits.

Alternatives: a CSS-only animation in the preview web view, which would not
cover the editor; a `TimelineView` or timer redraw, which would spend main-thread
time on every frame; encoding the glass in the imported JSON schema, which is
colors only and cannot describe a live backdrop.

Supersedes: none.
