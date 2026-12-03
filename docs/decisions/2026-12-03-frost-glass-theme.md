# Frost Glass theme

## Decision

Add **Frost Glass** as a third built-in editor theme with identifier `frost-glass`. The EditorKit theme owns the palette and keeps the editor background clear; the App layer owns an animated backdrop using `NSVisualEffectView` for the system frosted-glass material plus Core Animation layers for the ASCII field, aurora, scanlines, and sweep beam. A persisted Settings toggle controls the animation.

## Why

Frost Glass is inherently an AppKit visual effect, not an importable colors-only custom theme. Keeping the palette in EditorKit preserves the existing built-in theme architecture, while placing the animated material and layers in the App layer avoids introducing AppKit presentation behavior into lower packages. All decorative motion runs in Core Animation, so no timer, display link, or per-frame main-thread work is needed.

The backdrop pauses when animation is disabled, Reduce Motion is enabled, Increase Contrast is enabled, Low Power Mode is enabled, or the window is occluded. Increase Contrast also removes decorative layers and uses the standard opaque editor palette. The reserved identifier prevents an imported theme from shadowing the built-in. Resuming compensates the Core Animation clock so a paused animation continues from its frozen frame rather than jumping back to the start.

## Alternatives Considered

- Extend the custom-theme JSON schema with backdrop settings. This would make imported themes harder to validate and would couple a colors-only format to AppKit effects.
- Use `TimelineView` or a display link. This would move work onto the main thread and violate the editor performance rules.
- Apply the theme to preview and export in the same change. That broadens the change to WebKit, bridge themes, generated preview bundles, and export freezing; it can be a separate milestone if desired.
