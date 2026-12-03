# Prism Glass: a built-in editor theme with an animated glass backdrop

Plainsong gets a third built-in editor theme, `prism-glass` (Prism Glass): frosted glass with
film grain over slowly drifting prismatic light. Four soft light orbs, each blooming from a
brighter core into a warm halation fringe, and a dispersed spectral arc inside its own
halation glow sit under a tinted veil, a sheen across the top-leading corner, and a static
grain tile. The editor and the live preview draw with transparent backgrounds over it, so
the document column reads as one pane of glass.

EditorKit owns the effect: `PrismGlassBackdropView` (a layer-hosting `NSView`),
`PrismGlassLayerTree` (its Core Animation layers), `PrismGlassPalette` (light and dark
colors), `PrismGlassMotion` (placement and timing), `PrismGlassGrain` (the seeded tile),
and `MarkdownSyntaxTheme.prismGlass` (text colors with a clear background).
`MarkdownEditorTheme.backdrop(for:)` turns the theme and the accessibility settings into an
`EditorThemeBackdrop`. In the App, `PlainsongPreferences.themeBackdrop` drives
`ThemeBackdropBackground`, placed behind the whole document column (both panes, the jump
bar, the status bar and the inspector) and under the toolbar.

Motion: every animation is a repeating `CAAnimation` committed once, so the window server
interpolates it and the main thread does no per-frame work. Orbs drift at most 7% of their
own size over 27 to 41 seconds and breathe between 72-80% and 100% opacity over 9.5 to 15.5
seconds; the arc drifts over 33 seconds, swells by 3% over 23.5 seconds and breathes
between 70% and 100% over 18.5 seconds. Every period is
different, autoreversing with ease-in-out, so nothing pulses in step. The preferred frame
rate is 10 fps (6 to 12): the light moves a few points a second, so a frame every tenth of
a second steps it by less than a pixel, and every frame makes the window server composite
the whole window again, the toolbar's and sidebar's glass included. The light holds its
frame (paused, not reset) while the app is inactive or the window is occluded or minimized.
`docs/perf/2026-12-04-prism-glass-backdrop.md` has the measured cost.

Accessibility: Reduce Motion shows a still frame. Reduce Transparency makes the veil solid
and hides the light and the grain. Increase Contrast removes the backdrop and every color
falls back to the standard theme, through the same stored flag imported themes read.

Contrast is tested on what is drawn: `PrismGlassContrastTests` renders the backdrop without
grain at four window shapes and sixteen drift poses at full brightness and holds every text
color to 4.5:1 on the glass and on the code and frontmatter backgrounds, body text to 4.5:1
on the selection and other colors to 3:1, and the caret to 3:1. The first palette failed
this (dark muted text reached 2.9:1 where an orb's core met the sheen), which is why the
dark veil is 0.58 and the dark text colors are lighter than the light ones are dark.

Preview: while the backdrop shows, the live preview gets the theme value `prism-glass`
(`PlainsongPreferences.livePreviewTheme`): a transparent page in the editor's colors, with
spectral hairlines under large headings, across thematic breaks and down quotes. The
`theme` field was already a free-form string, and an unknown value gets the light
stylesheet with Mermaid following the system, so no bridge message or `PROTOCOL_VERSION`
changed. `test/prism-glass-theme.test.ts` checks the stylesheet against the worst pixels the
Swift test bounds. Export and Print still read `previewTheme`, so a saved page never
depends on the editor theme. An imported theme cannot use the id `prism-glass`. One
imported under that id before this release no longer loads; when it was the selected
theme, the built-in Prism Glass takes the selection and a notice says why the colors
changed and that the theme needs a new id.

A transparent stylesheet is not enough on macOS: `WKWebView` paints its own base
background under every page (white, or `#1e1e1e` when the page's `color-scheme` resolves
dark), and `underPageBackgroundColor = .clear`, which PreviewKit already sets, only colors
the overscroll area. A probe on macOS 27 measured `isOpaque == true` and a solid snapshot
pixel for a transparent body in both appearances. The macOS SDK has no public switch, so
for the `prism-glass` page alone `PreviewController.setTheme` turns WebKit's
`drawsBackground` key off (`PreviewPlatform.setDrawsBaseBackground`) and turns it back on
for every other theme. This is the SPI that M2 replaced with `underPageBackgroundColor`
for all pages; it returns here only for this theme, and only after `responds(to:)` finds
WebKit's `_setDrawsBackground:`, so a WebKit without it cannot raise an unknown-key
exception: the preview then stays opaque, where the theme's text is still readable (dark
text on white, light text on `#1e1e1e`). `PreviewTransparentThemeTests` fails when WebKit
stops answering the key.

Why: the owner asked (2026-12-04) for a frosted-glass theme with film grain, prism-like
color gradients and glow, and a background animation that does not draw attention.

Alternatives: real blur (`NSVisualEffectView`, SwiftUI materials) blurs what is behind the
window, not Plainsong's own light, and blurring a layer of the app's own needs Core
Animation backdrop filters that macOS does not offer publicly. The light is drawn already
soft (radial gradients), and the veil and grain give the frosted look at no per-frame cost.
SwiftUI `TimelineView` with `Canvas` or an animated `MeshGradient` redraws on the main
thread every frame, against the §12 typing budget. A Metal view would allow real dispersion
and noise, at the cost of a new rendering stack and GPU work per frame for movement Core
Animation already interpolates. Moving grain was rejected: flicker reads as noise and draws
the eye, and static grain also dithers the gradients' banding. A bridge message carrying
the palette to the preview (the deferred `setThemeTokens`, `docs/custom-themes-design.md`)
is not needed for a built-in theme whose stylesheet ships with the bundle. Exporting with
the theme was rejected: transparent pages print and share badly. For the preview pane,
painting a second glass in CSS inside the page was rejected: its light could not follow
the native backdrop's drift and pauses, so the two would part at the pane's edge; a Core
Image blend mode on the web view's layer would tint every text color with the light behind
it; and an opaque preview would cut a solid block out of the glass in the two-pane layout.
