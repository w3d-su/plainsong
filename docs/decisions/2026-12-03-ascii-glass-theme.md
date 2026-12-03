# ASCII Glass is a built-in theme animated by Core Animation alone

Plainsong gains a third built-in editor theme, ASCII Glass (`ascii-glass`), and a Themes
menu that lists every theme, the Animate Background toggle, and Import Theme…. Selecting
ASCII Glass changes three surfaces:

- **Editor.** Phosphor greens, cyan and amber over a clear text background, with one
  palette for light and one for dark. The palette is built once. While Increase Contrast
  is on, the built-in palette is `standard`, opaque background included. It has to be a
  different set of color objects: the editor chrome reassigns a color only when the
  object changes, and STTextView fixes its background as a `CGColor` when it is
  assigned. Each slot is also a named dynamic color that resolves to `standard` under
  Increase Contrast, for text colored just before the setting changed.
- **Window.** `ASCIIGlassBackdrop` sits behind the whole document column (editor,
  preview and inspector) and under the toolbar. It is a behind-window
  `NSVisualEffectView` with a layer-hosting view on top that carries the artwork: a field
  of ASCII glyphs that ripples through a glyph atlas, aurora blobs on slow orbits, a cloud
  mask, scanlines, a scanning beam and a sheen. It takes no clicks and is hidden from
  accessibility.
- **Preview.** The page gets `data-theme="ascii-glass"` (`"ascii-glass still"` while the
  animation is off). `ascii-glass.css` is bundled into `bundle.css`, and every rule is
  scoped to that attribute. The page is transparent over a frosted pane card; under
  Increase Contrast (`prefers-contrast: more`) it turns opaque and loses its glow.
  Export embeds the whole stylesheet but freezes `data-theme` to light or dark, so no
  ASCII Glass rule matches in an exported file, and the bridge is unchanged (no
  `PROTOCOL_VERSION` bump). Export resolves that light or dark from the system
  appearance, as the preview does, because ASCII Glass disables the Preview Appearance
  setting.

## Animation

Everything moves in Core Animation. Nested `CAReplicatorLayer`s lay out the glyph grid,
and one discrete `contentsRect` keyframe animation with an `instanceDelay` ripples the
whole grid while a slow opacity wave brightens it. The aurora and cloud blobs and the
beam are ordinary looping layer animations; the scanlines and the sheen stay still. Every
animation is capped with `preferredFrameRateRange`. There is no timer, no display link,
and no SwiftUI `TimelineView`, so the main thread does no work per frame. Pausing sets the root layer's
`speed` to 0 and keeps its `timeOffset`, and resuming continues from the same frame.

The backdrop holds a still frame whenever any of these is true:

- Animate Background is off (Themes menu, or Settings › Editor).
- Reduce Motion is on.
- Low Power Mode is on.
- The window is occluded.

The preview's two CSS animations stop under `still` and under
`prefers-reduced-motion: reduce`.

## Preview page base

The preview `WKWebView` normally paints an opaque page base. ASCII Glass turns it off
through `drawsBackground`, but only once the page has posted `ready`. A web view whose
base was turned off before its first load never painted that page: on 2026-12-03 a new
preview pane stayed blank under ASCII Glass. Until `ready`, the web view keeps its
base. When the requested base is off, the web view is also hidden (`alphaValue` 0), so a
white page never flashes over the glass. A reload after a WebContent termination waits
for `ready` again.

## Why

- **A built-in theme, not an imported one.** Schema v1 is colors only and requires an
  opaque editor background, so that an imported theme cannot hide the text
  (`2026-10-29-editor-custom-themes.md`). A translucent window and its animation need
  App code. The id `ascii-glass` is reserved, so an imported theme cannot shadow it.
- **Core Animation only.** Typing latency is a gate (agent.md §12). Animations committed
  to the render server cost the app nothing per frame, and pausing them for a hidden
  window or Low Power Mode saves energy. The hosted test
  `testHostedASCIIGlassTypingOverAnimatedBackdropStaysUnderFrameBudget` interleaves
  keystrokes over the moving backdrop and the still one
  (`docs/perf/2026-12-03-ascii-glass-typing.md`).

## Alternatives considered

- **SwiftUI `TimelineView` with `Canvas`.** Rejected: it evaluates a body and redraws on
  the main thread every frame, the work the typing budget forbids.
- **A timer or display link that draws text.** Rejected for the same reason.
- **A Metal shader.** More code and GPU work every frame for an effect that replicator
  layers already draw.
- **CSS animation in the preview only.** It would not reach the editor or the inspector.
- **Letting schema v1 accept a translucent background.** It reopens the readability
  problem that the custom-theme decision closed, and it would still give no animation.
