# Sparkle starts after the first workspace window attaches

`SparkleUpdateClient` creates `SPUStandardUpdaterController` with `startingUpdater: false`.
`AppUpdateCenter.startUpdaterAfterFirstWorkspaceWindow()` starts it once, when
`WorkspaceSceneReopener` sees the first admitted workspace window attach (or at once if one
already has). A later call schedules nothing: Sparkle 2.10.0 ignores a repeated
`startUpdater` only after a successful start, and each failed start shows a modal alert.
Builds with `PLAINSONG_UPDATES_ENABLED=NO` create no client and start nothing.

Why: the U3 local gate run on 2026-12-02 found that a launch on which Sparkle shows its
second-launch permission prompt (U-D3) opened no workspace window. The controller was
started from `PlainsongApp.init`, and Sparkle shows the prompt one main-queue turn after
`startUpdater`, before SwiftUI had opened the launch scene. With the prompt on screen the
scene was never opened, and after the prompt was answered the app had no window until a
Dock click or `open -a`. Reproduced on 2026-12-02 with a Debug build of `de1f7b8b` with updates
on, re-signed ad hoc under the test bundle identifier `app.plainsong.editor.promptcheck`:
the second launch showed only the prompt, and after Don't Check no window was on screen.
With the fix, the same launch shows the prompt in front of the workspace window, which has
restored the last file, and the window stays after either answer (Debug), and after Don't
Check in a Release build re-signed the same way. The first launch still
shows no prompt and the third shows none (`docs/auto-update-plan.md` §6).

Until the updater starts, Check for Updates… stays disabled (`canCheckForUpdates` is false)
and no scheduled check runs. A launch that never gets a workspace window starts no updater
until a reopen brings one.

Alternatives: open the workspace scene when launch settles with none attached. Rejected:
`WorkspaceSceneReopener` gets its `openWindow` action only from a scene that has appeared,
so it has nothing to open with on the failing launch, and the prompt would still race the
window. Start the updater in `applicationDidFinishLaunching`. Rejected: SwiftUI's launch
scene is not guaranteed to exist by then, which is the race this removes. Suppress the
prompt (`updaterShouldPromptForPermissionToCheckForUpdates`). Rejected: U-D3 asks on the
second launch.
