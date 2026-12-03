# Workspace themes on macOS

Settings › Appearance stores a workspace theme and an animation preference in the
shared `PlainsongPreferences`. Each window passes those values down through the
SwiftUI environment. Native is the default for new and existing installations.
An unknown stored theme also opens with Native.

Phosphor Tide draws its ASCII waves in a decorative `Canvas`. Only the wave view
subscribes to animation ticks. The active window updates at up to eight frames per
second. Inactive windows, Reduce Motion and the manual animation switch show
a still frame. Reduce Transparency and Increase Contrast use opaque panels.

Applying workspace styles through the existing editor theme importer would couple
window decoration to syntax colors and editor refreshes. Keeping these preferences
separate lets the user retain their editor and preview palettes when switching
workspace themes, including while a document is open.
