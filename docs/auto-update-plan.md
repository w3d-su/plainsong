# Auto-Update Plan (macOS)

> **Status: U1 adopted U-D1 and U-D3, 2026-10-29. V5 was decided on 2026-11-10: in-app
> updates are Must for 1.0 (`docs/decisions/2026-11-10-release-1.0-scope.md`).**
> U-D2 follows from V5 and V4 (unsigned DMG). The owner adopted U-D4, U-D5, U-D6 and
> U-D7 as proposed on 2026-11-10
> (`docs/decisions/2026-11-10-auto-update-feed-secret-and-signed-feed.md`). Adding Sparkle is a new Swift dependency, so the
> implementing PR carries a `docs/decisions/` entry (`project-reference.md` §2, §17.7). Sparkle facts
> below come from sparkle-project.org documentation (sandboxing, publishing, programmatic
> setup, customization), fetched 2026-10-29 and re-checked against Sparkle 2.10.0.
>
> U1 keeps `PLAINSONG_UPDATES_ENABLED=NO`. That build does not create or start an updater,
> makes no update network request, and hides Check for Updates… plus the Settings toggles.
> U-D3 (second-launch prompt, automatic checks after permission, automatic download off)
> applies only when the setting is YES. `SUFeedURL` and `SUPublicEDKey` stay empty until U2.
> U1 tests of the YES path use a fake client. Real Sparkle rejects the empty key and
> does not run a check until U2. The README describes in-app updates from the first
> release that has them, with the unsigned-build Gatekeeper caveat; U3 verifies it.

## 1. Baseline

- Distribution is a DMG attached to a GitHub prerelease by `.github/workflows/release.yml`
  (tag-triggered; since U2 the tag job also signs the update feed, §3.4). Until #262 the
  README listed "no auto-update" as a known limitation.
- The app is sandboxed with `com.apple.security.network.client`
  (`App/Plainsong.entitlements`). It is ad-hoc signed; Developer ID signing and
  notarization (release plan P1/P2) wait for Apple Developer Program membership.
- `CFBundleVersion` is the commit count (`git rev-list --count HEAD`), so it increases
  with every release. `MARKETING_VERSION` was `0.1.0` for alpha.1–alpha.5. Since V6 a
  tagged build takes it from the tag: `v0.9.0-beta.1` is `0.9.0`, and the prerelease
  suffix stays in the tag
  (`docs/decisions/2026-11-12-release-marketing-version-from-tag.md`). Sparkle compares
  `CFBundleVersion`, so the existing numbering works unchanged. Two betas of one version
  share a display version, and Sparkle's update dialog then adds the build numbers:
  "0.9.0 (312) is now available—you have 0.9.0 (305)".
- Users on alpha.1–alpha.5 have no updater. They must install the first build that has
  one by hand; every build after that updates itself.

## 2. Owner decisions

| ID | Question | Proposed answer | U1 |
|---|---|---|---|
| U-D1 | Mechanism | **Sparkle 2** (alternatives in §7) | 已採用 |
| U-D2 | Ship before or after Developer ID signing? | **Before, on unsigned builds.** V4 ships unsigned and V5 makes updates Must (`docs/release-1.0-scope.md` §1). The original proposal was after P1/P2; the 2026-11-10 probe in §5 removed its main reason | 已採用 (2026-11-10, from V4 and V5) |
| U-D3 | Default behavior | Ask on second launch (Sparkle's default); "Automatically check" on, "Automatically download and install" off until 1.0 | 已採用 |
| U-D4 | Feed host | `appcast.xml` on GitHub Pages (`gh-pages` branch), written by the release workflow | 已採用 (2026-11-10) |
| U-D5 | Channels | One stable feed plus a `beta` channel (`sparkle:channel`) that users opt into in Settings. Prereleases go to `beta` only | 已採用 (2026-11-10) |
| U-D6 | Signing secret in CI | Store the EdDSA private key as a GitHub Actions secret, used only by the tag job. This reverses the 2026-07-02 "no secrets" rule | 已採用 (2026-11-10) |
| U-D7 | Feed signing | Turn on `SURequireSignedFeed` (and its prerequisite `SUVerifyUpdateBeforeExtraction`) from the first release | 已採用 (2026-11-10) |


## 3. Design

### 3.1 App integration (App target only)

- Swift package `sparkle-project/Sparkle`, pinned by git revision
  `eef1a539a373c1f1a320624b1130fc5de7b2e100` (tag 2.10.0, at least two weeks old) in
  `project.yml` and linked only by the App target. MarkdownCore, EditorKit, PreviewKit
  and WorkspaceKit never import it (`project-reference.md` §17.3).
- One `SPUStandardUpdaterController`, created only when `PLAINSONG_UPDATES_ENABLED`
  is YES. U1 tests of that path use a fake client and do not start Sparkle. Real
  Sparkle rejects the empty `SUPublicEDKey` and does not check a feed until U2 fills
  the key and `SUFeedURL`. A **Plainsong › Check for Updates…** item is placed after
  About through `CommandGroup(after: .appInfo)`. It is enabled from
  `SPUUpdater.canCheckForUpdates`, as in Sparkle's SwiftUI sample.
- The controller is created with `startingUpdater: false` and started once, when the
  first workspace window attaches. Sparkle's second-launch prompt is a window: started
  from `PlainsongApp.init`, it appeared before SwiftUI opened the launch scene, and that
  scene did not open (§6). Until the start, Check for Updates… is disabled.
- Settings › General gets "Automatically check for updates", "Automatically download and
  install updates" and "Receive beta updates". These bind to `SPUUpdater` properties
  (`automaticallyChecksForUpdates`, `automaticallyDownloadsUpdates`) and to the allowed
  channel set (updater delegate `allowedChannels(for:)`).
- Privacy: system profiling stays off (`SUEnableSystemProfiling` unset). The only network
  call is the HTTPS feed and archive download. Preview CSP and the Allow Remote Images
  policy are untouched.

### 3.2 Sandboxing

Sparkle supports sandboxed apps through its XPC services:

- `Info.plist`: `SUEnableInstallerLauncherService = YES`, `SUFeedURL`, `SUPublicEDKey`.
  The Downloader service (`SUEnableDownloaderService`) is not needed, because the app
  already holds `network.client`.
- Entitlements: `com.apple.security.temporary-exception.mach-lookup.global-name` with
  `$(PRODUCT_BUNDLE_IDENTIFIER)-spks` and `$(PRODUCT_BUNDLE_IDENTIFIER)-spki`.
- `Scripts/release.sh` re-signs Sparkle's `Installer.xpc`, `Downloader.xpc`,
  `Autoupdate`, `Updater.app` and the framework, innermost first. Signing never uses
  `--deep`. It re-signs before the app bundle so the outer signature is valid, then
  checks each nested item with `codesign --verify --strict` and the finished app with
  `codesign --verify --deep --strict` (verification only). A shipped plist whose
  `PLAINSONG_UPDATES_ENABLED` is not `NO` must have the pinned EdDSA public key, the expected
  HTTPS feed (`https://w3d-su.github.io/plainsong/appcast.xml`), `SURequireSignedFeed`,
  and `SUVerifyUpdateBeforeExtraction`. The key check matches Sparkle's decoder:
  Foundation's whitespace trim, no padding repair, and no interior whitespace.
  Non-zero trailing base64 bits are accepted. The feed check strips quotes only.
  CI runs the same guard on the Debug Info.plist after the ui-performance build.
  `--self-test` (from `make test-packages`) also requires `project.yml` to carry the
  pinned key and feed, so a mistaken edit fails before a tag.
  The installer-launcher key and the mach-lookup
  exceptions are present even when the flag is NO. They do not start the updater, and
  the temporary exceptions need a separate pass before a Mac App Store submission.

### 3.3 Quit and relaunch safety

Sparkle installs by terminating the app and relaunching the new one. Termination must go
through the normal `applicationShouldTerminate` path, so the app-global autosave flush
(`project-reference.md` §4 step 6), recovery stores and window-state quit rules
(`docs/window-state-gates.md` §6.3) all run. An update must never bypass a refusal to
quit, such as a save that cannot complete.

### 3.4 Release pipeline

1. `make release` builds and signs the DMG as today, with the Sparkle re-sign step.
2. `Scripts/make-appcast.sh` runs Sparkle's `generate_appcast` over a folder that holds
   the published `appcast.xml` (fetched from `gh-pages`) and the new DMG. It signs the
   DMG, and signs the feed when the app sets `SURequireSignedFeed`, with the EdDSA key
   from the `SPARKLE_ED_PRIVATE_KEY` secret, passed on standard input. The script fails
   unless the new item's download comes out signed: `generate_appcast` only warns, and
   leaves the download unsigned, when the secret is not the private half of the app's
   `SUPublicEDKey`. Earlier items stay
   in the feed without their DMGs. Release notes are GitHub's generated notes for the
   tag, embedded in the item as Markdown. Delta updates are not generated, because the
   job has only the new DMG.
3. The tag job keeps creating the **draft** GitHub Release and attaches the signed
   `appcast.xml` to it. Publishing the feed is a second, manually dispatched workflow
   (`publish-appcast`) that the owner runs after publishing the release. Users therefore
   never receive a build the owner has not released. It holds no key: it checks that
   the release is published, that the feed names that tag's download and only this
   repository's releases, and that in each channel of the published feed its newest build
   is at least the published one, then commits `appcast.xml` to `gh-pages`. A feed is
   built from the feed that was published when its tag ran. Publish each release's feed
   before pushing the next tag; a feed built earlier lacks that release, the check
   refuses it, and re-running the tag's Release workflow rebuilds it.
4. `generate_appcast` takes each item's `sparkle:minimumSystemVersion` from the app's
   `LSMinimumSystemVersion` (14.0, `project-reference.md` §1). A tag with a hyphen (`v0.9.0-beta.1`)
   carries `<sparkle:channel>beta</sparkle:channel>` (U-D5), so only users who turned on
   Receive beta updates are offered it.
5. While `SPARKLE_ED_PRIVATE_KEY` or the app's `SUPublicEDKey` is absent the tag job
   builds no feed, and it fails if the build has updates on. It also fails when
   `gh-pages` exists and cannot be read, so a feed is never built without the published
   one. `Scripts/make-appcast.sh --self-test` runs on every release
   run with a throwaway key (`make test-appcast` locally).

### 3.5 Keys

- Generate the EdDSA pair once with Sparkle's `generate_keys` on the owner's Mac. Keep
  the private key in the login Keychain plus an offline backup, and copy it into the
  Actions secret (U-D6). The public key goes into `Info.plist`.
- Sparkle documents that rotating EdDSA keys needs a Developer ID-signed disk image, and
  that changing the Apple certificate and EdDSA key in the same release is unsupported.
  **Never change both at once.** Losing the private key strands every installed copy:
  with V4's unsigned builds there is no Developer ID image to rotate through.

## 4. Work packages

| PR | Scope | Owner needed? |
|---|---|---|
| U1 | Decision entry; Sparkle package; updater controller; menu item; Settings toggles; Info.plist keys and entitlements; release-script re-signing; unit and hosted tests (§5) | No. `SUFeedURL` and `SUPublicEDKey` are empty strings until U2. YES is covered with a fake client, not a live Sparkle check |
| U2 | `make-appcast.sh`, the feed step in `release.yml`, and the `publish-appcast` workflow (#257). U2b: `SUFeedURL`, `SUPublicEDKey`, `SURequireSignedFeed` and `SUVerifyUpdateBeforeExtraction` in every build, and `PLAINSONG_UPDATES_ENABLED=YES` in release builds (#258). The README described in-app updates in #262 | Done on 2026-11-10: the owner generated the key pair and added the `SPARKLE_ED_PRIVATE_KEY` secret |
| U3 | End-to-end update gate (§5 U-G4–U-G8) against a local test feed, then against the real feed with unsigned builds | **Yes**: the owner runs the real-feed pass on unsigned builds, including a second Mac (§6) |

U1, U2 and U2b are merged (#232, #257, #258). `0.9.0-beta.1` (build 226, `1d8449f8`),
published on 2026-11-14, is the first tagged release with updates on, and its signed
feed is on `gh-pages`. A local run on 2026-12-02 against a loopback HTTPS feed passed
U-G4, U-G6 and U-G7 and part of U-G5, and measured U-G8's RSS cost (§5). It found that
Sparkle's second-launch prompt leaves the app with no workspace window, which
`0.9.0-beta.1` has too; #328 fixed it on `main` (§3.1, §6). What remains for U3: U-G5's
warm-session recovery copy and U-G8's typing half, both local; the owner's decision on
U-G8's RSS cost; then the owner's real-feed pass on unsigned builds from `0.9.0-beta.1`
to `0.9.0-beta.2`, which also covers the quarantine and Gatekeeper risk and repeats the
no-window check (§6). U-G9 needs a Developer ID–signed build, so it waits with signing
(release plan P1/P2; `docs/release-1.0-scope.md` V4), and so does the ad-hoc → Developer
ID transition test (§6).

## 5. Gates

U1 closes U-G1 and U-G2. U-G3's unsigned path passed on 2026-10-29:
`PLAINSONG_UNSIGNED=1 make release` ran `codesign --verify --strict` on Installer.xpc,
Downloader.xpc, Autoupdate, Updater.app, Sparkle.framework, and the app, then
`build/release` was deleted. The Developer ID path is the same signer plus
`-o runtime --timestamp` and stays open until a signed release, because this machine has
no Developer ID identity. On 2026-12-02, against a local HTTPS feed, U-G4, U-G6 and U-G7
passed, U-G5 passed in part, and U-G8's RSS cost was measured (below). The open parts of
U-G5 and U-G8 and the real-feed pass on unsigned builds remain for U3; U-G9 needs a
signed build.

Unsigned Gatekeeper probe, 2026-11-10 (owner-run, macOS 27, Apple Silicon). Two Release
builds of `main` at `2a555d9` (`CFBundleVersion` 9001 and 9002, arm64 only, ad-hoc
signed and re-signed as `Scripts/release.sh` does, bundle identifier
`app.plainsong.editor.updatetest`, `PLAINSONG_UPDATES_ENABLED=YES`). The 9001 disk image
carried a `com.apple.quarantine` attribute, and the steps had the owner drag the app out
with Finder and approve it once with Open Anyway; whether that first launch was blocked
was not recorded. Check for Updates… offered 9002 from
`http://localhost:8765` (the test build added `NSAllowsLocalNetworking`), with the
archive signed by a throwaway EdDSA key. After Install and Relaunch the app ran as
0.1.9002 with no Gatekeeper prompt, and a later launch from Finder had none either. This
is one update on one Mac. It does not close U-G4: the feed was not HTTPS, and bookmarks,
recents, preferences and the recovery store were not checked. The builds, key and feed
were deleted afterward.

Local HTTPS gate run, 2026-12-02 (agent-run, macOS 27.0, Apple M1 Pro). One Release build
of `main` at `b385eddc` (arm64, `PLAINSONG_UPDATES_ENABLED=YES`, Sparkle 2.10.0) was
copied into versions 9101–9107. Each copy set the bundle identifier
`app.plainsong.editor.updategate`, the matching `-spks`/`-spki` mach-lookup names,
`SUFeedURL` `https://localhost:8443/appcast.xml`, and the public half of a throwaway
EdDSA key. 9106 also set `LSMinimumSystemVersion` 99.0. Each copy was re-signed ad hoc
the way `Scripts/release.sh` signs, innermost first, so every version had its own code
identity (cdhash), and passed `codesign --verify --deep --strict` before
`Scripts/make-dmg.sh` packed it. Each feed was one item made by `generate_appcast` with
the arguments `Scripts/make-appcast.sh` uses (the download prefix was the local server),
then checked with `sign_update --verify`. The server listened on loopback only. Its
throwaway certificate (SAN `localhost`, valid 7 days) was trusted by the owner for SSL
to `localhost` only, for this run. The app ran sandboxed in its own
container. It was driven through its own menus and windows, and every result was checked
from the shell: the running binary's `CFBundleVersion`, the container's preferences and
`Application Support/Plainsong` stores, the files on disk, and the feed server's request
log. Not covered here: Gatekeeper and quarantine. The installed copy came from a DMG
mounted in a shell and carried no quarantine attribute, so the real-feed pass decides
that for unsigned builds (§6), and U-G9 for signed ones. The EdDSA keys, the
certificate's private key, the builds and the feeds were deleted afterward.

Two defects came out of the run. Neither is caused by installing an update:

- When Sparkle shows its second-launch prompt ("Check for updates automatically?",
  U-D3), the workspace window does not open. Only the prompt appears, and after it is
  answered the app has no window until a reopen event (a Dock click or `open -a`). This
  reproduced on a plain `open -a` launch and did not happen on the same build once the
  prompt had been answered. In the run it first appeared on the relaunch after the
  9101 → 9102 update, the first launch at which Sparkle asked. `0.9.0-beta.1` starts
  the updater the same way (`startingUpdater: true` from `PlainsongApp.init`), so its
  users meet the defect at their second launch. #328 fixed it the same day, before
  `0.9.0-beta.2` (§3.1).
- While a restored recovery copy of a file that is no longer on disk is shown, Open and
  Open Recent are refused, as for any detached document, but with the wrong reason ("The
  cached editor session for trashme.md no longer matches that file") instead of the
  missing-file refusal. Update installs are unaffected. #327 fixed it on `main` the same
  day: the copy now gets the missing-file refusal that a detached document gets.

- [x] **U-G1** Layering: `git grep -n -w Sparkle -- Packages` has no hit; only the App
  target links Sparkle. `Scripts/check-sparkle-layering.sh` runs from `make test-packages`.
- [x] **U-G2** Info.plist and entitlements contain exactly the keys in §3.2. A hosted test
  reads them from the built bundle. `PLAINSONG_UPDATES_ENABLED=NO` does not start an updater.
  U1 leaves `SUFeedURL` and `SUPublicEDKey` empty.
- [ ] **U-G3** `codesign --verify --strict` passes for every nested Sparkle item and for
  the app in both the unsigned and Developer ID paths of `Scripts/release.sh`.
  The finished app is also `codesign --verify --deep --strict` (verification only).
  A non-`NO` shipped plist must pass the key, feed, and signed-feed guard.
  The key check matches Sparkle's decoder, and the feed check strips quotes only.
  Unsigned path: passed 2026-10-29, including the review-fix pass
  (`codesign --verify --strict` on each nested item, `--deep --strict` on the app,
  and the shipped-plist guard). The release directory was deleted afterward.
  Developer ID path: implemented, not executed.
- [x] **U-G4** Build N updates to N+1 from a local HTTPS test feed with the app sandboxed.
  The new `CFBundleVersion` runs afterwards, and the security-scoped bookmarks,
  recents, preferences and recovery store survive the update.
  Passed 2026-12-02. Check for Updates… offered 9102 to 9101, and Install and Relaunch
  ran 9102. Three more updates followed (9103, 9104, then 9107 on the beta channel); the
  installed bundle ended with 9107's exact cdhash. The preferences were snapshotted before
  the first update, after 9102 and after 9107. After 9102 the only difference was
  Sparkle's `SULastCheckTime`. After 9107 the editor font size, line numbers off and
  layout mode were as set before the first update. The autosave interval held the 30 s
  set before 9103 for U-G5. Receive beta updates (`PlainsongReceivesBetaUpdates`), turned
  on before 9107 for U-G7, was still on. The other differences were Sparkle's keys
  (`SUEnableAutomaticChecks`, `SULastCheckTime`, `SUSendProfileInfo`) and the Settings
  window's saved frame and selected tab, which changed as that window was used. 9103 and
  9104 had no snapshot of their own. Open Recent kept the folder and the single file
  outside it, and both opened from their bookmarks with no prompt after the update. The
  recovery store held a text recovery record for an open file moved to the Trash (see
  U-G5). After 9102 relaunched, its 128-byte text was byte-identical and the editor
  showed it as the file's unsaved copy. The no-window defect above was found here.
- [ ] **U-G5** With a dirty document open, Install and Relaunch saves it first or is
  refused. Nothing is lost, and the warm sessions' recovery copies are intact.
  Saving and refusal passed 2026-12-02, with the autosave interval at 30 s so edits
  stayed unsaved. Saved first: the shown `hello.md` and the warm `second.md` both had
  unsaved edits, and both were written in the same second that Install and Relaunch was
  pressed, before 9103 started.
  Refused: `drafts/` was read-only, and Install and Relaunch with an unsaved
  `locked.md` ended in "Could Not Quit: locked.md still has changes that are not safely
  saved or recovered". The app stayed on 9103, the file was unchanged and the editor kept
  the edit. After the folder was writable again, the same staged update saved the file
  and installed 9104. An uncertain Trash result was also refused ("already requires
  filesystem reconciliation") until Stop Tracking cleared it. The result was uncertain
  only because the sandbox refuses to list `~/.Trash`; #329 fixed that on `main`, and
  `b385eddc` predates it. The file's editor copy,
  edited afterwards, was then persisted as its recovery copy at quit and restored by
  9102 (U-G4).
  Open: the warm-session clause. That recovery copy belonged to the shown document; no
  warm session's recovery copy was checked across an update. `prepareForTermination()`
  persists shown and warm sessions from one list (`workspaceMutationTerminationSessions()`),
  but that is code evidence, not this end-to-end check. To close it: with a session that
  holds a recovery copy in the warm cache (not shown), have one update refused and
  install another, and compare the recovery record's bytes after the refusal and after
  the relaunch.
- [x] **U-G6** A tampered archive, a tampered feed, and an archive signed with another
  EdDSA key are all rejected.
  Passed 2026-12-02 against 9104, which stayed 9104 each time; every feed carried
  9105. Archive with 4 bytes changed after signing: offered, downloaded, then "The
  update is improperly signed and could not be validated". Feed edited after signing
  (`minimumSystemVersion` 14.0 → 13.0): "The update feed is improperly signed and could
  not be validated", and no archive request. Archive signed with a second throwaway key,
  in a feed re-signed with the app's key: downloaded, then rejected as improperly signed.
  Feed with its signature removed: rejected like the edited feed, and no archive request.
- [x] **U-G7** A build whose `minimumSystemVersion` is higher than the running macOS is
  not offered; a `beta` item is offered only when the beta setting is on.
  Passed 2026-12-02 on macOS 27.0. 9106 (`minimumSystemVersion` 99.0) got only Sparkle's
  "Your macOS version is too old" notice, with OK and no install button, and the archive
  was never requested. 9107 on the `beta` channel: "You're up to date!" with Receive beta
  updates off. With it on, 9107 was offered and installed.
- [ ] **U-G8** Typing latency and app host RSS ([release performance gates](release-performance.md)) are unchanged with the
  updater running. Record the result under `docs/perf/`.
  RSS measured 2026-12-02 (`docs/perf/2026-12-02-updater-typing-memory-ab.md`, 20
  interleaved pairs, updater off and on): host RSS is 2.6 MB higher with the updater
  running (paired median, higher in 19 of 20 pairs; arm medians 156.05 vs 153.45 MB).
  That is a fixed cost, not "unchanged", although 156 MB is 39% of the 400 MB budget.
  Open: whether that cost is accepted. It is the owner's decision; accepting it means a
  `docs/decisions/` entry and rewording this gate to host RSS within the release
  performance memory budget, with the updater's cost recorded.
  Open: the typing half. The run timed only EditorKit's keystroke handler
  (`testTypingLatencyStaysUnderFrameBudget`: a tight `handleProposedChange` loop on a
  windowless `STTextView`, with no run-loop turn), which was unchanged within noise.
  Sparkle's timers and callbacks could not run between those keystrokes, and the feed
  check came at launch, before the typing. To close it: an A/B of the app-backed typing
  test (`AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget`)
  with an update check in flight while it types, for example from a feed server that
  holds its response. The 2026-12-02 run predates #328; on `main` the updater starts
  only after the first workspace window attaches (§3.1), so the feed log has to show
  that every B run requested the feed and that the request was still open during the
  typing. A B run without that request ran with Sparkle unstarted and does not count.
- [ ] **U-G9** Clean-machine pass: the owner installs a signed build N on a second Mac,
  publishes N+1, and the update installs with no Gatekeeper prompt.

## 6. Risks

| Risk | Mitigation |
|---|---|
| Unsigned (ad-hoc) builds: the sandboxed download is quarantined, and the updated app may hit Gatekeeper's "Open Anyway" again after every update | Did not happen in the 2026-11-10 probe (§5): one update, one Mac, macOS 27. Repeat it in U3 on the real feed, across two consecutive updates and on a second Mac. Until then the README warns that macOS may ask again after an update |
| Ad-hoc → Developer ID transition | Keep the EdDSA key fixed through the transition (§3.5). Test it explicitly when signing resumes (release plan P1/P2), with U-G9. U3's unsigned passes cannot cover it (V4) |
| Private key loss or leak | Offline backup; the key is only in the tag-job secret; `SURequireSignedFeed` |
| A broken release reaches every user | Draft-first publishing (§3.4 step 3). Beta channel first. A fix ships as N+2; Sparkle never downgrades |
| An update interrupts unsaved work | §3.3 and U-G5 |
| Sparkle's second-launch prompt leaves the app with no workspace window | Found in the 2026-12-02 local run (§5); `0.9.0-beta.1` already shipped with it. Fixed the same day (#328): the updater starts after the first workspace window attaches (§3.1, `docs/decisions/2026-12-02-start-sparkle-after-first-workspace-window.md`). Checked on Debug and Release builds with updates on, re-signed under a test bundle identifier: the prompt launch showed the prompt and the workspace window with the last file restored, and the window stayed after Don't Check (and, on Debug, after Check Automatically). `UpdaterLaunchOrderAppTests` covers the start order. Repeat the check on the real feed, and check there that Plainsong › Check for Updates… is enabled once the workspace window is up: the item now waits for the deferred start, and the local runs did not open the menu |

## 7. Alternatives considered

- **No dependency: check the GitHub Releases API and show "a new version is available"
  with a download link.** No install, no XPC services, no entitlement exceptions, and it
  works for unsigned builds today. It does not meet "auto-update", so it is only a
  fallback if Sparkle is rejected or U-D2 is decided against.
- **Mac App Store.** The store updates the app, but it needs the Developer Program and
  App Review, and `project-reference.md` §15 puts direct distribution first.
- **Homebrew cask.** Useful as an extra channel; it updates only for Homebrew users, and
  only when they run `brew upgrade`.
- **A custom installer.** It would repeat Sparkle's signature checking and sandbox
  installer work with less review behind it.
