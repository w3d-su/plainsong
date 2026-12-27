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
   After the push, including a no-change retry, the workflow compares the release file
   with the committed blob and requires an HTTP 200 with identical bytes at the shipped
   URL. It makes up to 15 requests, 10 seconds apart, to allow for deployment. A failed
   check leaves the pushed branch intact. The owner can correct the Pages deployment
   and repeat the same dispatch. `python3 Scripts/ci/check_public_appcast.py` checks
   the public endpoint against the remote `gh-pages` file without a checkout or token.
   The check neither enables Pages nor verifies the signature cryptographically.
   On 2026-12-15 this check failed with HTTP 404 at the shipped URL. The raw branch
   file was available and matched `de3e8284` byte for byte (6,136 bytes, SHA-256
   `f25fcb1d13dee0908fec035ae6af9f7323ba9c1256395c23e85de251bed7b300`).
   The published `v0.9.0-beta.1` release asset had the same SHA-256. The repository
   reported `has_pages: false`. On 2026-12-24 Pages was enabled from the root of
   `gh-pages`, with the owner's approval, and the same check passed: HTTP 200 with
   the same 6,136 bytes. The signatures of the feed and of the `v0.9.0-beta.1` DMG
   also verified against the `SUPublicEDKey` in `project.yml`. No installed app has
   been checked against the public feed yet.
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
`0.9.0-beta.1` has too. #328 fixed it on `main` (§3.1, §6). On 2026-12-15 the
isolated tests covered warm recovery across two processes and app-backed typing
with an outstanding Sparkle request (§5.1). U-G5 still needs a warm copy across a
real installation. The owner accepted U-G8's measured cost on 2026-12-24 (§5).
The public feed has been live since 2026-12-24 (§3.4). The owner's unsigned update from
`0.9.0-beta.1` to `0.9.0-beta.2` is still to come, and also covers quarantine, Gatekeeper
and the no-window check (§6). U-G9 needs a Developer ID–signed build, so it waits with signing
(release plan P1/P2; `docs/release-1.0-scope.md` V4), and so does the ad-hoc → Developer
ID transition test (§6).

## 5. Gates

U1 closes U-G1 and U-G2. U-G3's unsigned path passed on 2026-10-29:
`PLAINSONG_UNSIGNED=1 make release` ran `codesign --verify --strict` on Installer.xpc,
Downloader.xpc, Autoupdate, Updater.app, Sparkle.framework, and the app, then
`build/release` was deleted. The Developer ID path is the same signer plus
`-o runtime --timestamp` and stays open until a signed release, because this machine has
no Developer ID identity. On 2026-12-02, against a local HTTPS feed, U-G4, U-G6 and U-G7
passed, U-G5 passed in part, and U-G8's RSS cost was measured (below). U-G8 closed on
2026-12-24. The open part of U-G5 and the real-feed pass on unsigned builds remain for
U3; U-G9 needs a signed build.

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
  That recovery copy belonged to the shown document. On 2026-12-15 the two-process
  hosted probe (§5.1) confirmed byte identity for a dirty warm session across refusal,
  retry and relaunch. The end-to-end gate still requires the owner to repeat the
  warm-session comparison through a refused Sparkle update and an actual N → N+1
  installation.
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
- [x] **U-G8** With the updater running, typing latency is unchanged and app host RSS stays
  within the memory budget ([release performance gates](release-performance.md)), with the
  updater's cost recorded under `docs/perf/`. Until 2026-12-24 this gate asked for host RSS to
  be unchanged too. The owner accepted the measured RSS cost that day
  (`docs/decisions/2026-12-24-updater-memory-cost-accepted.md`).
  RSS measured 2026-12-02 (`docs/perf/2026-12-02-updater-typing-memory-ab.md`, 20
  interleaved pairs of Debug products, updater off and on): host RSS is 2.6 MB higher with
  the updater running (paired median, higher in 19 of 20 pairs; arm medians 156.05 vs
  153.45 MB).
  That is a fixed cost, not "unchanged", although 156 MB is 39% of the 400 MB budget.
  The December 2 typing probe timed a windowless EditorKit handler before #328.
  The [2026-12-15 Release run](perf/2026-12-15-updater-validation.md) used the
  app-backed editor and deferred startup (§3.1). In 20 pairs, all 40 updater-on
  typing and memory runs held a real Sparkle request across the sample. None of the
  40 updater-off runs requested the feed. Maximum hosted edit latency was 10.077 ms
  off and 9.195 ms on. The paired median edit differences went both ways (+0.033,
  −0.099 and +0.172 ms), so the run found no consistent slowdown. Maximum host RSS was
  141.969 and 142.031 MiB respectively.
  The paired median RSS change was +1.531 MiB, higher in 13 of 20 pairs, with an
  order effect. The absolute hosted budgets passed. Physical key-to-screen latency
  remains open under `project-reference.md` §12.
- [ ] **U-G9** Clean-machine pass: the owner installs a signed build N on a second Mac,
  publishes N+1, and the update installs with no Gatekeeper prompt.

### 5.1 Local update validation

From the repository root on a Mac with Xcode, XcodeGen and an unlocked screen, run
`python3 Scripts/update-validation/run.py recovery` for U-G5 or
`python3 Scripts/update-validation/run.py performance --pairs 20` for U-G8. `both` runs
both in sequence. `smoke` exercises just the two updater configurations and the
loopback request, with no typing or memory sample. `performance --pairs 1` runs this
smoke check before a discarded warm-up and one pilot pair using the same products.
`--prepare-only` generates the isolated project without building.
To repeat a measurement without recompiling, pass the original `build/update-validation-…`
directory from a local `smoke`, `performance` or `both` run as `--reuse-products DIR`.
The runner checks the host IDs, test plans, feed and arms again and writes new evidence
under `DIR/repeat-…`. The measurements describe the original products, including their
original source changes. Rebuild after a Swift, dependency or project change.
The runner reserves one IPv4 loopback listener before project generation and keeps
it until the run ends. Each measurement gets a fresh request log and waits for its
handlers to finish. Reuse binds the port embedded in the two hosts before creating
the repeat directory or launching either host. If it is busy, wait for it to become
available or omit `--reuse-products` to build on a newly allocated port.
On a shared Mac, wait for package and hosted compilation to finish and use the same
lock as the iOS runners. Check for concurrent compilers outside the lock as well.

```sh
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock \
  python3 Scripts/update-validation/run.py performance --pairs 20 --reuse-products "$DIR"
```

Run performance pairs on an idle Mac. Each invocation prints a fresh directory under
`build/` containing `run.json`, `.xcresult` bundles, host logs and evidence. The
original directory also holds the source snapshot and Release build logs. Retain
the logs and JSON with any reported result.
`make test-ci-tooling` exercises the evidence checks using fixtures and loopback sockets.

- **U-G5** uses the normal application delegate termination callback in an isolated
  XCTest host with updates off. Only this Release build defines `DEBUG` for the
  recovery host's in-memory history stores. The generated `PlainsongTests` target
  contains only the recovery test. It switches away from a real file, removes that
  fixture, installs its text recovery context and changes the cached source after an
  older record is on disk. The test verifies that no window shows the dirty warm
  session. A write fence on the second, visible document forces refusal. Clearing it
  allows a retry and saves the second document. At both boundaries and after another
  process loads the store, the test compares the source as UTF-8 bytes, including a
  combining accent, emoji and CRLF. The plist timestamp can change. `recovery.json`
  requires a matching ID, revision, byte count and SHA-256 and a new process ID.
  Ordinary hosted tests exercise the same fixture using a fresh app state in one process. The actual
  Sparkle refusal and N → N+1 installation with a warm copy remain a separate gate.
  On 2026-12-15 the two hosted runs passed on macOS 27.0 (26A428), Xcode 27.0
  (27A5194q), arm64, `c8eda469` with these validation changes. PID 71653 refused
  termination and then accepted the retry. PID 71765 restored the dirty text and
  missing-file prompt. All three disk reads returned record
  `21ba8345-2f7c-4512-b9aa-96240cd625e0`, revision 1, 38 UTF-8 bytes, SHA-256
  `30c0a71ef955fbc9dc7f5b68300881d6a27774ae8e9a1d5e95b1bcda17ca4eb6`.
- **U-G8** builds two Release test hosts from the same source with testability enabled,
  `DEBUG` absent and a unique shared bundle ID. Only this generated project enables local networking
  and automatic checks against `http://localhost` on an ephemeral loopback port.
  Downloads are disabled. The server holds the GET and never sends a feed, so no
  installation, signing key, certificate trust or preference seeding is needed.
  The `PLAINSONG_UPDATE_VALIDATION` build flag adds a background check after production
  updater startup and tags its request with the host PID. A must create no client and
  make no request. B requires an active Sparkle session and one matching GET spanning
  the entire hosted measurement on the same uptime clock. A missing, duplicated,
  late or disconnected request invalidates the run. See each `*.requests.json`.
  A discarded warm-up runs both arms for both workloads. Each measured pair alternates
  AB and BA with fresh processes for typing and memory. After each pair, `summary.json`
  keeps all measured samples, arm medians, maxima and paired B−A medians. Require
  `pairs == requested_pairs`, an empty `failures` list and a successful exit. A
  sample at or above 16 ms or 400 MiB host RSS fails the run, including in warm-up.
  The runner retains those samples and finishes the other workload. A missing or
  invalid sample stops collection. The 1 MiB editor test times
  insertion through the SwiftUI layout turn, including pair insertion and three marked
  updates plus commit. It cannot establish physical key-to-screen latency. The memory
  test measures the host with eight warm sessions and two settled live views. It
  records WebKit helper RSS and count separately. Both RSS fields use 1,048,576 bytes
  per unit, as in `PerformanceBudgetTests`. Record the run and any regressions under
  `docs/perf/`. The owner accepted the cost measured on 2026-12-02 and 2026-12-15; a
  clearly larger one needs a new decision.

The owner still controls Pages settings, real-feed upgrades on unsigned builds,
quarantine and Gatekeeper checks on a second Mac, and any HTTPS trust changes.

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
