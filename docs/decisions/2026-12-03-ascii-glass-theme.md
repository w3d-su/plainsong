# ASCII Glass theme: transparent chrome over an animated ASCII field (2026-12-03)

## Context

Agent.md §11 defines two built-in editor themes (`standard`, `graphite`) whose `text`,
`caret`, and `background` slots are opaque. The product goal here is a third built-in,
**ASCII Glass**: the document floats over frosted glass while a field of ASCII glyphs
ripples behind it. That goal contradicts three standing assumptions:

1. the editor background is opaque and drawn by the text view;
2. the preview page owns its own opaque background color;
3. animation in a text editor is gratuitous motion.

## Decision

**Editor.** `MarkdownEditorTheme.asciiGlass` (`"ascii-glass"`, reserved like the other
built-ins) resolves to a `MarkdownSyntaxTheme` whose background is transparent in both
appearances. Its syntax colors are one named dynamic color per slot, evaluated once per
process, so light/dark follow the window appearance without reloading the document.
Increase Contrast still falls back to the opaque built-in colors (dynamic lookup keyed
off `EditorThemeDynamicColor.increaseContrast`), and ASCII Glass deliberately extends
that fallback to the *background* — transparent chrome is illegible under Increase
Contrast, so the slot resolves opaque.

**Backdrop.** The window background is a new AppKit view, `ASCIIGlassBackdropView`,
inserted as a SwiftUI `.background` of the document column in `WorkspaceWindow`. It
stacks: `NSVisualEffectView` (`.underWindowBackground`, `.active`) for the blur, then
the artwork, then a sheen. The artwork is pure Core Animation, so all motion runs in
the render server with zero per-frame main-thread work (§12):

- a CAReplicatorLayer grid of glyph cells, one CATextLayer per cell cloned by the
  replicator, with per-instance animation delays forming diagonal ripple waves;
- glyphs are pre-rendered into a single CGImage atlas (one cell per ramp glyph
  `·:-=+*#%@`) and each replicator cell animates `contentsRect` through the atlas —
  a sprite-sheet walk, no text layout after setup. Alpha is baked into the atlas per
  glyph — the resting dot whispers at low ink while crest glyphs reach full ink — so
  the quiet field stays calm behind prose and only the ripples read as waves;
- three aurora blobs (teal/blue/magenta radial gradients) orbit on slow keyframe paths;
- a soft cloud mask modulates field intensity; a slow scan beam crosses occasionally.

**Motion policy.** `ASCIIGlassMotionPolicy` animates only when the theme's animation
preference is on, the window is visible, Reduce Motion is off, and Low Power Mode is
off. Window visibility is `NSWindow.isVisible`, not `occlusionState`: on macOS 27
betas `occlusionState` is a constant bit pattern that never includes `.visible` for
any window (verified with a bare-`NSWindow` harness), so keying off it freezes the
field forever. `isVisible` is reliable across versions, and the render server already
throttles compositing for fully covered windows on its own. When paused, replicator/blob animations are removed, not merely slowed. A
`themeBackgroundAnimationEnabled` preference (default on) is exposed in Settings ›
Editor and in the Themes menu; it also controls the preview CSS animations through the
`still` token.

**Preview.** The bridge's `setTheme` value becomes `"ascii-glass"` (plus the word
`still` when animation is off) instead of the system/light/dark picker value; the
picker is disabled in Settings while the theme is active because the theme styles the
preview itself. `ascii-glass.css` uses `:root[data-theme~="ascii-glass"]` word-match
selectors appended after `base.css`: monospace type, phosphor-on-dark / teal-on-light
accents matched to the editor palette, visible Markdown punctuation (`#` heading
markers, `>` quote markers, ASCII list bullets, backticked inline code), terminal-window
code chrome `[-][+][x]`, and two small animations (blinking cursor after h1, marching
`hr` rule). Both honor `prefers-reduced-motion` and the `still` token. The page itself
is transparent: the web view's `drawsBackground` is disabled through the existing
KVC probe (`PreviewController+PageBackground.swift`), and a translucent scrim on
`#preview-root` dims the glyphs behind the prose. Static export is unaffected because
`freezeExportTheme` rewrites any non-light/dark `data-theme` to the system value before
serializing — ASCII Glass rules therefore can never leak into exported HTML.

## Consequences

- The theme is the first built-in whose editor background is not opaque;
  `hasClearBackground` gates the backdrop, the preview transparency, and the settings
  copy.
- No new dependencies; artwork uses only Quartz/Core Animation. The preview bundle
  grows by one stylesheet (~9 KB) and stays within the §7.4 budget.
- Per-frame cost is render-server-only; main-thread work is limited to layout-time
  replicator rebuilds (window resize), which are cheap grid reconfigurations.
- The KVC `drawsBackground` probe remains private-API-adjacent but read-only in effect:
  it sets a documented-on-iOS property that AppKit's WKWebView happens to respond to.
  If a future macOS removes the accessor, the probe no-ops and the preview falls back
  to its opaque card — degraded, not broken.

## Alternatives considered

- **NSWindow-level blur with vibrancy-free compositing**: rejected because the glyphs
  must sit *between* the glass and the text, which requires layering inside the window.
- **Metal/CAEmitterLayer particle field**: more impressive but per-frame state and a
  heavier implementation for no readability benefit; sprite-sheet replicators hit the
  same visual notes within §12's constraints.
- **Animating in the editor pane itself**: rejected; motion belongs behind the prose,
  never inside the caret's viewport.
