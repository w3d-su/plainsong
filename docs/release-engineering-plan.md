# Release Engineering Plan (R14)

> **Status: P5 COMPLETE (2026-07-05); R14 CLOSED. Unsigned alpha cleared for public distribution. P1/P2 signing remain DEFERRED until Apple Developer Program membership.**
> `project-reference.md` §15 locks the direction: "Sign to Run Locally" for dev; hardened runtime +
> notarization scripted later; direct distribution first, App Store optional. This document
> turns that into ordered work packages with gates. Owner decisions are marked **[owner]**.

Created 2026-07-02. Current state (2026-10-28): `LICENSE` committed (MIT then;
GPL-3.0-or-later since 2026-11-06, see
`docs/decisions/2026-11-06-gpl-3.0-or-later-license.md`); packaging
(`make release`, P3) and unsigned release CI (`release.yml`, P4) landed; v0.1.0-alpha.1 is
published. The `v0.1.0-alpha.2` tag completed the first end-to-end P4 CI run and created a
draft prerelease with the build-67 unsigned DMG and filename-only `.sha256`; that GitHub
release was never published and stayed a draft. **v0.1.0-alpha.3 was published 2026-10-15**
as a GitHub prerelease, built by Release workflow run 38696363613 from `main` at `05bcc30`
(build 146). Its asset `Plainsong-0.1.0-146-unsigned.dmg` (SHA-256
`5707c4623a4fd4dce2255864d8972af46c0c0477d4fd55e01208647f5e5e47fc`) was verified as
universal (arm64 + x86_64) with a valid ad-hoc signature and the sandbox +
`com.apple.security.network.client` entitlements present. Because alpha.2 was never
published, alpha.3's auto-generated changelog compares against alpha.1.
**v0.1.0-alpha.4 was published 2026-10-21** as a GitHub prerelease, built by Release
workflow run 39605975561 from `main` at `60e5ac1` (build 160). It is a fix and
performance release (single-file open/save under the sandbox, large-document typing and
scroll, Files sidebar, preview leak on close, Experimental WYSIWYG thumbnails after a
same-length reload) with no new features. Its asset
`Plainsong-0.1.0-160-unsigned.dmg` (SHA-256
`f0d8ef32cfbfbd9df70df2bc50c50ffb6a7604abdeb1f4140e4abb2b89c1e716`) passed the alpha.3
checks (universal arm64 + x86_64, valid ad-hoc signature, sandbox entitlements present;
`CFBundleVersion` 160). Its entitlements also carry `com.apple.security.get-task-allow`,
which Xcode adds for the ad-hoc "Sign to Run Locally" identity and is not in
`App/Plainsong.entitlements`; it is harmless for an unsigned alpha but must be absent from a
Developer ID build (P1). `PLAINSONG_UNSIGNED=1 make release` was also run locally before the
tag, from `main` at `15913f8` (build 159, one commit before the tag, without #154).
**v0.1.0-alpha.5 was published 2026-10-28** as a GitHub prerelease, built by Release
workflow run 40542268140 from `main` at `a210f85` (build 189). It is a privacy fix
(the live preview no longer requests remote images while Allow Remote Images is off, #193)
and a performance release (EditorKit line numbers, cache-trim revalidation, lazy Mermaid and
woff2-only KaTeX, single-flight and segment-cached preview renders (#215), viewport-only
Experimental WYSIWYG click hit-testing (#214), workspace scan pruning). It also completes
Workspace Search (⇧⌘F reveals a hidden sidebar, #216) and renders an unclosed leading `---`
as a thematic break instead of frontmatter (#220). It is the first release built by #192's
stripped-executable pipeline. The tag first pointed at `1428bf1` (build 178, Release run
40015666675); that draft was never published, and on 2026-10-28 the tag was moved to
`a210f85` so alpha.5 also ships the 11 commits after it (#210-#223). Its asset
`Plainsong-0.1.0-189-unsigned.dmg` (SHA-256 `11726426a10e0675ee6db87778e83730dbc7dab8e719aea9fa63691a28415420`) passed the alpha.3
checks (universal arm64 + x86_64, valid ad-hoc signature, sandbox entitlements present;
`CFBundleVersion` 189). The private `plainsong-dsym` workflow artifact holds the
matching dSYM. The CI DMG is 9,787,396 bytes with a 20,065,952-byte universal executable,
and its entitlements carry no `com.apple.security.get-task-allow`. Before the first tag, `PLAINSONG_UNSIGNED=1 make release` ran locally from `main`
at `1428bf1` (build 178). That run produced a 9,583,665-byte DMG (alpha.4: 12,797,391), a
19,831,696-byte universal executable (32.2 MiB before #192), and an 18.5 MB dSYM zip whose
per-architecture UUIDs matched the executable. Its entitlements no longer carried
`com.apple.security.get-task-allow`, which alpha.4's did. Through alpha.5 `MARKETING_VERSION` was fixed at `0.1.0`. Since 2026-11-12 a
tagged build takes it from the tag (`v0.9.0-beta.1` builds as `0.9.0`); the build number stays the commit count
(P0.5) and the prerelease label still lives only in the tag name. Alpha.3 was already published, so
alpha.4's auto-generated changelog compares against alpha.3, and alpha.5's against alpha.4. Per-DMG
clean-machine spot-checking remains good practice and is not a release blocker after R14/P5
closed with alpha.1. Developer ID signing and notarization remain deferred with P1/P2. The
app builds and runs locally with the sandbox and `com.apple.security.network.client`
entitlements.

## P0 — Decisions before any pipeline work [owner]

**All P0 decisions were made by the owner on 2026-07-02** (Decision Log entry of the same
date). P1 pipeline work is unblocked.

| # | Decision | Decided 2026-07-02 |
|---|---|---|
| P0.1 | License | **MIT**, copyright `w3d-su`. `LICENSE` file committed; README License section updated. **Superseded 2026-11-06:** GPL-3.0-or-later, because the macOS editor links STTextView under GPLv3 (`docs/decisions/2026-11-06-gpl-3.0-or-later-license.md`). |
| P0.2 | Distribution channel for alpha | **Direct download** (DMG via GitHub Releases or site). App Store is deliberately left as a future decision — not scheduled, to be re-evaluated later; sandbox-on keeps it possible. |
| P0.3 | Update mechanism | **None for alpha** (manual downloads). Sparkle or any updater needs its own Decision Log entry; revisit at beta. |
| P0.4 | Crash/feedback channel | **No telemetry**; feedback via GitHub Issues. Any crash reporter is a new dependency → Decision Log. |
| P0.5 | Version scheme | **`0.x` marketing version + monotonically increasing build number** stamped by the release script. **Extended 2026-11-12 (V6: `1.0.0`, with `0.9.x` betas before it):** a tagged build's marketing version is the `X.Y.Z` of its tag, `vX.Y.Z` or `vX.Y.Z-<prerelease>`; the prerelease suffix is not in the app. A build without a tag keeps `0.1.0`. The build number is unchanged (`docs/decisions/2026-11-12-release-marketing-version-from-tag.md`). |

**License obligations for every published build (since 2026-11-06).** The app bundle must
contain `Contents/Resources/LICENSE` (`project.yml` copies it), and the release notes must
name the release tag as the corresponding source (GitHub lists the tag's source archives
next to the DMG). Check both before publishing a draft release.

## P1 — Identity & signing — DEFERRED (owner decision 2026-07-02)

The owner is not purchasing Apple Developer Program membership for the alpha. Alpha
builds ship **unsigned** via `PLAINSONG_UNSIGNED=1 make release` (ad-hoc signature,
"-unsigned" DMG suffix), with the Gatekeeper bypass documented in README "Installing
(alpha)"; build-from-source remains the zero-friction path for the open-source repo.
P1/P2 resume unchanged when membership is purchased (target: before any beta / wider
distribution). The steps below are retained for that moment.

- Enroll/confirm Apple Developer Program team; create **Developer ID Application**
  certificate (direct distribution does not use App Store certs).
- Audit entitlements for the hardened runtime: App Sandbox stays ON, keep
  `com.apple.security.network.client` (Decision Log 2026-06-12), user-selected read/write +
  security-scoped bookmarks. No JIT/unsigned-memory exceptions should be needed; WKWebView
  works under hardened runtime without them.
- `project.yml`: add a Release signing configuration (identity via build setting or
  environment, never a committed secret); keep "Sign to Run Locally" for Debug.
- Gate: `codesign --verify --deep --strict` and `spctl --assess` pass on a Release build.

## P2 — Notarization — DEFERRED (with P1)

- Script `xcrun notarytool submit … --wait` + `xcrun stapler staple` using an App Store
  Connect API key (stored outside the repo; CI secret if/when automated).
- Gate: notarized, stapled app launches with no Gatekeeper prompt on a clean macOS 14 VM
  (first-launch quarantine test), sandbox intact.

## P3 — Packaging

Scaffolding landed 2026-07-02: `Scripts/release.sh` (build → sign → notarize → staple →
DMG → checksum, env-driven credentials, `PLAINSONG_SKIP_NOTARIZE=1` for pre-P2 smoke runs)
and `Scripts/make-dmg.sh`, wired to `make release`.

First real run 2026-07-05 (owner's Mac): `PLAINSONG_UNSIGNED=1 make release` produced
`Plainsong-0.1.0-56-unsigned.dmg` end-to-end (build number 56 from git commit count,
SHA-256 `7ce63ecd…0153b3c`, bypass instructions printed). Known cosmetic note: newer
macOS warns that `hdiutil create` is deprecated in favor of `diskutil image create`;
hdiutil still works and stays until compatibility needs force a change.

- DMG via a scripted `hdiutil` flow (`Scripts/make-dmg.sh`) — no new dependency needed;
  `create-dmg` would require a Decision Log entry and isn't justified for a plain
  app-plus-Applications-symlink layout.
- `make release`: clean Release build → sign → notarize → staple → DMG → checksum
  (`shasum -a 256`), stamping P0.5 version/build numbers.
- Marketing version (since 2026-11-12): `Scripts/release-version.sh` resolves it before
  the build. An explicit `PLAINSONG_MARKETING_VERSION` wins. Otherwise it is the `X.Y.Z`
  of the release tag: `PLAINSONG_RELEASE_TAG` locally, or `GITHUB_REF_NAME` on a tag run.
  Otherwise it is `0.1.0`. A tag that is not `vX.Y.Z` or `vX.Y.Z-<prerelease>` stops the
  run before anything is built. `make test-packages` runs the script's self-test.
  A simulated tag passed locally on 2026-11-12. On 2026-11-14 the
  [tag workflow](https://github.com/w3d-su/plainsong/actions/runs/43627649807)
  built [v0.9.0-beta.1](https://github.com/w3d-su/plainsong/releases/tag/v0.9.0-beta.1)
  from `1d8449f8`. The published DMG is `Plainsong-0.9.0-226-unsigned.dmg`.
- [x] Gate: `make release` is reproducible on a dev machine from a clean checkout with only
  documented env (unsigned path verified 2026-07-05, build 56). The signed-path run
  re-verifies this gate when P1/P2 resume.

**Stripped executables and private dSYMs.** `Scripts/release.sh` passes
`PLAINSONG_STRIP_SHIPPED_BINARY=YES`. Only the Release configurations for
`Plainsong` and `PlainsongPDFRenderer` enable `DEPLOYMENT_POSTPROCESSING=YES`,
`STRIP_INSTALLED_PRODUCT=YES` and `STRIP_STYLE=all` in response. Xcode writes
each dSYM, strips the executable and signs the stripped bytes. Ordinary Release
and Release test builds stay unstripped. On a Developer ID build the script
signs the renderer before the app and checks the signing identifier, hardened
runtime, timestamp and exact sandbox entitlements on every renderer slice.

The script checks the UUID and architecture of every shipped slice against
its dSYM and stores `Plainsong.app.dSYM` and `PlainsongPDFRenderer.dSYM` together
in `Plainsong-<version>-<build>[-unsigned].dSYM.zip` next to the DMG. This private
archive has no `.sha256` file and stays out of the release upload globs.
See the [renderer checks](evidence/2026-12-16-export-review/release.json) for
the unsigned build. The following historical measurements from 2026-10-22
predate the renderer. They used `PLAINSONG_UNSIGNED=1 make release` on builds
161 and 162, with only documentation changes between them.

| | Before | After |
|---|---|---|
| `Contents/MacOS/Plainsong` (universal) | 32.2 MiB | 18.3 MiB |
| `Plainsong.app` | 37.4 MiB | 23.5 MiB |
| DMG | 12.1 MiB | 9.4 MiB |
| dSYM (zip) | 62.3 MiB (not packaged) | 17.1 MiB |

A copy re-signed under a separate bundle ID launched and kept running. In a live `sample`
of it the app frame reads `??? (in Plainsong)`; `atos` against the dSYM from the zip resolves
the same address to `main (in Plainsong) (PlainsongApp.swift:0)`. To symbolicate a crash
report: unzip the build's dSYM, check `dwarfdump --uuid` against the report's binary image
UUID, then run `atos -arch <arch> -o Plainsong.app.dSYM/Contents/Resources/DWARF/Plainsong
-l <load address> <addresses…>`. For a renderer crash use
`PlainsongPDFRenderer.dSYM/Contents/Resources/DWARF/PlainsongPDFRenderer`
with the renderer's UUID and load address.

## P4 — Release CI (unsigned path implemented 2026-07-05)

`.github/workflows/release.yml` runs on `v*` tags and `workflow_dispatch` only (never
per-push, per the 2026-07-02 CI-cost decision): macos-15 runner, full-history checkout
(build number = commit count), `PLAINSONG_UNSIGNED=1 make release`. Tag runs upload the
DMG + SHA-256 to the tag's GitHub Release — created as a **draft prerelease** when absent,
so the owner still authors the notes and presses publish. Dispatch runs attach the DMG as
a workflow artifact for pipeline verification without touching Releases. Every run (tag or
dispatch) also uploads the zipped dSYM as the `plainsong-dsym` workflow artifact, kept 90
days and never attached to a Release; download it for any build that gets published, since
crash reports from that DMG can only be symbolicated with it. Public-repo macOS minutes
are free. Since auto-update U2 the tag job reads one secret, `SPARKLE_ED_PRIVATE_KEY`, to
sign the update feed it attaches to the draft release
(`docs/decisions/2026-11-10-auto-update-u2-feed-pipeline.md`); without it, or without
a `SUPublicEDKey` in the app, the job builds no feed.

- Secrets (Developer ID cert keychain import + notary API key) become repo secrets only
  when the signed path resumes with P1/P2.
- [x] Gate: one tagged release produced end-to-end by CI. Verified 2026-07-09: pushing
  `v0.1.0-alpha.2` ran Release workflow run #1 to success in ~3 minutes and created the
  draft prerelease with the DMG + `.sha256` (filename-only format) and auto-generated
  notes; the owner reviews and publishes. The artifact family already passed the P5
  clean-machine test with alpha.1; spot-checking each published DMG on install remains
  good practice and is not a release blocker (R14/P5 closed; owner stance 2026-07-09).

## P5 — Alpha readiness checklist

- [x] P0 decisions recorded in the Decision Log (2026-07-02).
- [x] LICENSE committed (MIT at the time; GPL-3.0-or-later since 2026-11-06); README states license + GitHub Issues feedback channel.
- [x] Alpha DMG installs and launches on a second Mac via the documented Gatekeeper
  bypass, opens a folder workspace, edits/saves, and renders the preview offline
  (owner-verified 2026-07-05 with `Plainsong-0.1.0-56-unsigned.dmg`). (Original
  signed+notarized wording resumes with P1/P2.)
- [x] WYSIWYG remains Experimental/off by default in the shipped build (owner-verified in Settings on the second Mac, 2026-07-05; checklist §D.4 unchanged).
- [x] `docs/perf-log.md` budgets re-verified on the Release configuration (2026-07-05,
  owner's Mac, Xcode beta 27A5194q): all §12 budgets pass with margin — typing 0.525 ms max,
  highlight 8.5/10.1 ms, preview medians 46.7/14.7 ms, file open 32.0 ms, 149.3 MB host RSS.
  See "Release Configuration Verification (P5)" in `docs/perf-log.md`.
- [x] Known-limitations section in README (single-file sibling assets, MDX placeholders, image policy, WYSIWYG scope, no auto-update).

**P5 is fully checked as of 2026-07-05 and R14 is closed: the unsigned alpha is cleared
for public distribution** (tag + GitHub Release with the DMG and SHA-256). The unsigned P4
workflow and tagged CI path are verified. Spot-checking each published DMG on install remains
good practice and is not a release blocker. P1/P2 signing and the signed CI path resume when
Apple Developer Program membership is purchased.
