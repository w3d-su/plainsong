# Glass themes: three built-in editor themes over a blur of what is behind the window

Plainsong gets three built-in editor themes that share one engine: Glacier Glass
(`glacier-glass`), Dusk Glass (`dusk-glass`) and Frosted Glass (`frosted-glass`). Each is
frosted glass with film grain over a blur of whatever is behind the window. Glacier adds
slowly drifting cool light (blue, periwinkle and teal) under the glass, Dusk warm light
(peach, rose and amber), and Frosted none. The editor and the live preview draw with
transparent backgrounds over it, so the document column reads as one pane of glass. They
replace Prism Glass (`prism-glass`), the rainbow theme this branch first proposed, which
never shipped.

EditorKit owns the effect. `GlassBackdropView` holds an `NSVisualEffectView`
(`.behindWindow`, material `.hudWindow`, state `.active` so it stays clear while another
app is active) under a layer-hosting view for `GlassLayerTree`: the blur limit, the glow
(four light orbs, each blooming from a brighter core into a halation fringe, and a
dispersed arc inside its own halation), a tinted veil, a sheen across the top-leading
corner, and a static grain tile. `GlassPalette` has the six palettes (three themes, light
and dark), `GlassMotion` the placement and timing, `GlassGrain` the seeded tile, and
`MarkdownSyntaxTheme.glass(_:)` the text colors with a clear background.
`MarkdownEditorTheme.backdrop(for:)` turns the theme and the accessibility settings into
`EditorThemeBackdrop.glass(theme, style)`. In the App, `PlainsongPreferences.themeBackdrop`
drives `ThemeBackdropBackground`, placed behind the whole document column (both panes, the
jump bar, the status bar and the inspector) and under the toolbar; switching between glass
themes keeps the view and recolors it.

Every animation is a repeating `CAKeyframeAnimation` committed once. EditorKit samples
the eased Catmull–Rom drift, opacity and scale at 100 ms intervals, as discrete keyframes
in the shape Core Animation documents for that mode: one more key time than values, from
0 to 1, each value shown from its key time until the next. Glass windows reuse
the same grain image and standard animation definitions. Each layer plays its own copy,
so the window server holds each sample until the next key time and each window can pause
independently. Orbs drift at most 7% of their own size over 27 to 41 seconds and breathe
between 72-80% and 100% opacity over 9.5 to 15.5
seconds; the arc drifts over 33 seconds, swells by 3% over 23.5 seconds and breathes
between 70% and 100% over 18.5 seconds. Every period is different, autoreversing with
ease-in-out, so nothing pulses in step. The preferred frame rate is 10 fps (6 to 12). At
its fastest the largest orb moves about 34 points a second in a 1280-point window, but
the light is so soft that a frame every tenth of a second changes a pixel by at most
about one level in 8 bits. The light holds its frame (paused, not reset) while the app is
inactive or the window is occluded or minimized. Frosted has no light and adds no animation.
`docs/perf/2026-12-04-glass-theme-backdrop.md` records the original continuously
interpolated animations. `docs/perf/2026-12-04-glass-discrete-frames.md` compares both implementations.

## The blur limit

What the material shows depends on what is behind the window, so the text colors alone
cannot keep their contrast. Reading the material's layers in our own process on macOS 27
gives its recipe: the blurred backdrop (radius 30, saturation 1.9 light and 1.6 dark), a
fill (0.965 gray at 0.48 light, 0.157 gray at 0.40 dark), a tone layer (0.96 with the
darken blend light, 0.08 with the lighten blend dark) and a 5% desktop tint. Over a black
window the light material is about 0.44 gray; over a white page the dark material is about
0.68 gray. Rendered over those, under the thin veils the owner chose, dark body text
reached only 3.2:1 to 4.1:1 over a white browser page and dark accent colors 2.4:1 to
3.8:1; light body text held (5.3:1 or more) over a black window, but light accent colors
fell to 2.4:1 to 4.5:1.

`GlassLayerTree.limit` bounds it the way the material bounds its own tone layer: a gray
layer composited with the window server's darken blend in dark glass and lighten blend in
light glass, by name (`"darkenBlendMode"`, `"lightenBlendMode"`) on
`CALayer.compositingFilter`, so whatever shows through is clipped to at most 0.28 gray
(dark) or at least 0.75 gray (light). Content within the limit shows through unchanged:
in dark glass anything behind the window darker than about 36% gray (the material's own
fill adds to it), in light glass anything lighter than about 55%. Brighter (dark) or
darker (light) content flattens to the limit. The names are QuartzCore's own filter names,
which AppKit's material uses in this process; `GlassBackdropViewTests` checks that the
limit carries them. Were one ever not recognized, the limit would draw as an ordinary
opaque gray: the glass would stop showing what is behind it but keep its text readable.

Contrast is tested on what is drawn, without depending on the material or the macOS
version: `GlassContrastTests` assumes what shows through may be anything from black to the
limit (dark) or the limit to white (light), renders the smooth layers over both ends at
four window shapes and sixteen drift poses at full brightness, and holds every text
color to 4.5:1 on the glass and on the code and frontmatter backgrounds, body text to
4.5:1 on the selection and other colors to 3:1, and the caret to 3:1. Meeting that at the
chosen limits lightened ten of Glacier's and Dusk's dark text colors and darkened ten of
their light ones by a few percent, and made the dark code and frontmatter backgrounds a
darker tint of the veil instead of a lighter one; Frosted's colors already passed.

The film grain is drawn over those layers, so the test puts it over every rendered color
(`GlassGrainModel`, from the tile's own bytes and the layer's opacity) before measuring.
The 4.5:1 is held against the grain averaged over its tile, which is the luminance around
a glyph. Light and dark specks balance, so the average moves a pixel about 3% of the way
to mid-gray: light glass gets darker, dark glass lighter, and either loses 2 to 3% of
its contrast. That pushed six of Glacier's and Dusk's text colors (eight slots) just under
4.5:1, by 0.01 or less; each moved one or two 8-bit levels darker (light) or lighter
(dark), and the preview's bounds and three of its colors moved by as much. A single speck
is not held to 4.5:1. The strongest (alpha 0.9 under the layer's 0.08 to 0.09, about 6% of
the tile) lower the contrast beside them by up to a fifth, to about 3.7:1 for the closest
colors (estimated from the tile's bytes over the worst smooth pixel), but a speck is one
static point of texture, not a background a glyph sits on. Holding every speck to 4.5:1 would take
either grain several times fainter, which no longer reads as film, or muted and accent
colors near 5.5:1 on the smooth glass, which flattens them toward the body text. Text is
instead held to 3:1 under the strongest speck, which keeps the grain from growing into a
background.

## Accessibility

Reduce Motion shows a still frame. Reduce Transparency hides the blur, the limit, the light
and the grain and makes the veil solid. Increase Contrast removes the backdrop and every
color falls back to the standard theme, through the same stored flag imported themes read.

## Preview

While a glass theme shows its backdrop, the live preview gets that theme's id
(`PlainsongPreferences.livePreviewTheme`): a transparent page in the theme's colors, from a
shared block for all three and a short block per theme for text, headings, links and
rules. The `theme` field was already a free-form string, and an unknown value gets the
light stylesheet with Mermaid following the system, so no bridge message or
`PROTOCOL_VERSION` changed. `test/glass-themes.test.ts` checks each theme's stylesheet
against the worst pixels the Swift test bounds for that theme. Export and Print still read
`previewTheme`, so a saved page never depends on the editor theme. An imported theme
cannot use a glass theme's id. One imported under such an id before this release no
longer loads; when it was the selected theme, the built-in theme takes the selection and a
notice says why the colors changed and that the theme needs a new id.

A transparent stylesheet is not enough on macOS: `WKWebView` paints its own base
background under every page (white, or `#1e1e1e` when the page's `color-scheme` resolves
dark), and `underPageBackgroundColor = .clear`, which PreviewKit already sets, only colors
the overscroll area. A probe on macOS 27 measured `isOpaque == true` and a solid snapshot
pixel for a transparent body in both appearances. The macOS SDK has no public switch, so
for the glass pages alone `PreviewController.setTheme` turns WebKit's `drawsBackground` key
off (`PreviewPlatform.setDrawsBaseBackground`) and turns it back on for every other theme.
This is the SPI that M2 replaced with `underPageBackgroundColor` for all pages; it returns
here only for these themes, and only after `responds(to:)` finds WebKit's
`_setDrawsBackground:`, so a WebKit without it cannot raise an unknown-key exception: the
preview then stays opaque, where the theme's text is still readable (dark text on white,
light text on `#1e1e1e`). `PreviewTransparentThemeTests` fails when WebKit stops answering
the key.

## Why

The owner asked (2026-12-04) for a frosted-glass theme with film grain, prism-like color
gradients and glow, and a background animation that does not draw attention. Reviewing
test builds, they asked for colors less like a rainbow (three palettes: Glacier, Dusk and
Pearl), for frosted glass that renders what is under the window, for the palettes over that
blur, for more transparency, for fainter light, and finally to keep Glacier and Dusk over
the blur and the blur alone (with Pearl's text colors) as three themes.

## Alternatives

- Keep Prism Glass's own opaque light under the glass: the owner chose glass that shows
  what is behind the window.
- Raise the veil until the text holds over any content: the dark veil would need about
  0.6 with the light under it, close to the opacity the owner had found not see-through
  enough, and it would dim dark content that is already readable.
- A more opaque material, such as `.sidebar` or `.underWindowBackground` (fill 0.80 to
  0.84): only a fifth of what is behind the window would show.
- Measure what is behind the window and adapt: reading other windows needs the Screen
  Recording permission.
- A Core Image blend filter for the limit: `layerUsesCoreImageFilters` renders the layer
  in the app's process, which does not see the behind-window backdrop, and costs main-thread
  time.
- SwiftUI `TimelineView` with `Canvas` or an animated `MeshGradient` for the light redraws
  on the main thread every frame, against the §12 typing budget. A Metal view would add a
  rendering stack and GPU work per frame for movement Core Animation already interpolates.
- Moving grain: flicker reads as noise and draws the eye; static grain also dithers the
  gradients' banding.
- A lower frame rate for the light: at 5 fps WindowServer's cost stayed within the noise
  of 10 fps in interleaved samples, and each frame would change a pixel by up to two
  levels instead of one.
- A bridge message carrying the palette to the preview (the deferred `setThemeTokens`,
  `docs/custom-themes-design.md`) is not needed for built-in themes whose stylesheet ships
  with the bundle. Exporting with these themes was rejected: transparent pages print and
  share badly. An opaque preview would cut a solid block out of the glass in the two-pane
  layout.
