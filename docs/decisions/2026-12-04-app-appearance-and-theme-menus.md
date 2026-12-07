# An app appearance setting, and theme switching from the View menu

Plainsong gets an app-wide appearance preference, `AppAppearance` (System, Light, Dark;
default System), stored as `Plainsong.settings.appAppearance`. `AppAppearanceController`
keeps `NSApp.appearance` equal to it: nil for System, `.aqua` for Light, `.darkAqua` for
Dark. `PlainsongApp.init` binds it, and `applicationWillFinishLaunching` applies it again
in case `NSApp` did not exist yet, so the first window opens in the saved appearance.
Hosted tests do not bind it: the test host shares the installed app's defaults, and a
saved Dark must not change every hosted test's appearance.

Two ways to change it, both editing the same preferences:

- Settings › General › Appearance, beside the existing Settings › Editor › Theme. Settings
  stays where each preference lives and the only place to import, reveal, or remove a theme.
- View › Appearance and View › Editor Theme, submenus with checkmarks after Toggle
  Workspace Search. They switch without opening Settings and stay enabled with no
  document open. No shortcut: the owner did not ask for one, and §6.4 puts the menu first.

The preview theme picker keeps its stored values (`system`, `light`, `dark`), but its first
choice is now labeled Automatic: `prefers-color-scheme` in the `WKWebView` follows the
view's effective appearance, so it follows the app appearance rather than macOS once the
app overrides it. Export already resolves it from `NSApp.effectiveAppearance`, which
includes the override.

Why: the owner asked (2026-12-04) for a way to switch themes, both the overall light or
dark look and the editor color theme, and asked for an assessment of View menu or
Settings. Both: Settings holds the preference, the View menu makes switching one click,
which is how Typora offers themes (a top-level Themes menu, §17 rule 12).

Alternatives: follow macOS only. The Human Interface Guidelines advise against an
app-specific appearance setting, but the owner asked for one, and System stays the default.
Replace the preview picker with the app appearance. Rejected: it would drop a preview
that stays dark in a light app, which users can choose today. A top-level Themes menu
like Typora's. Rejected: View already holds the other display choices (layout, sidebar,
inspector), and one more top-level menu crowds the bar. A toolbar button. Not built: the View
menu already makes the switch one click, and a toolbar item can follow if asked for.
