# Add an app-level ASCII Frost theme

On December 3, 2026, Plainsong gained a second app-level appearance, ASCII Frost. The
existing editor and preview theme pickers control separate surfaces; an app theme needs
to coordinate both without making either picker stop working. `AppTheme` is therefore a
small preset layer: choosing Plainsong applies the standard editor palette and the system
preview appearance, while choosing ASCII Frost applies the Frost editor palette and the
Frost preview. The existing pickers remain independent overrides after the preset is
chosen, and the preset is persisted separately in `Plainsong.settings.appTheme`.
The editor's built-in id is `builtin-ascii-frost`, not `ascii-frost`, so an imported theme
that predates this feature keeps the unprefixed id. The preview and app preset retain
`ascii-frost`; the editor id is an internal picker key rather than a promise about the
preview palette name.

The native backdrop is an `NSVisualEffectView` with a tint, aurora gradients, and two
pre-rendered monospaced glyph tiles repeated by `CAReplicatorLayer`. Core Animation moves
the tiles, so the window does not re-layout text or walk a glyph canvas at display refresh.
The editor background and gutter are transparent; the preview keeps an almost-opaque
reading card. This preserves long-form text contrast while letting the frost show through
the editor and window chrome.

The system accessibility settings are part of the visual model, not an optional polish.
Reduce Motion, Reduce Transparency, or Increase Contrast stops the motion; Reduce
Transparency and Increase Contrast also switch to an opaque workspace surface. Low Power
Mode, application inactivity, and an occluded or miniaturized window stop the animation
without removing the static composition. The user-facing animation switch only changes
motion; the static Frost look remains available.

Preview HTML/PDF export freezes Frost with `data-motion="static"` and a concrete
light/dark Mermaid base. The static document also records the invocation appearance in
`data-appearance`; the stylesheet no longer follows the viewer's
`prefers-color-scheme`, so a file exported at night stays dark when opened during the day.
Print remains light, matching the existing paper rule. The still preview variant
(`ascii-frost-still`) is selected when the animation switch is off or when Low Power Mode,
app inactivity, or window occlusion pauses the native scene. Reduce Motion, Reduce
Transparency, and Increase Contrast remain stylesheet-level media queries.

Alternatives considered:

- A SwiftUI `TimelineView`/`Canvas` full-window backdrop was rejected because it redraws
  the glyph field on the main actor at display cadence and can contend with editor input.
- A fully translucent editor or reading card was rejected because the moving field reduces
  text contrast for long documents. The Frost identity stays in the chrome and atmosphere.
- Making Frost a fourth preview-only palette was rejected; it would not coordinate the
  editor, native chrome, and settings affordance as one theme.
- Reusing the animation in exported HTML was rejected because exports must remain stable
  and deterministic; the static composition keeps the look without runtime motion.

Tests cover preset persistence and fallback, still-preview selection, the motion-policy
veto matrix, editor contrast fallbacks, preview CSS/Mermaid mapping, static HTML output,
and the existing HTML/PDF/Print theme matrices.
