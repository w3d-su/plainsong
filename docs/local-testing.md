# Local testing

Use these commands from the repository root after the normal bootstrap. They
need Python 3.9 or newer and use the existing project tools. The watcher runs
in the foreground. It installs no hooks or background services.

| While working | Command |
| --- | --- |
| See which checks would run | `make test-plan` |
| Check the current edits once | `make test-changed` |
| Fastest focused entry point | `make test-fast TEST_FILE=path/to/test.swift` |
| Run one hosted XCTest method | `make test-method TEST_METHOD=PlainsongTests/Class/testMethod` |
| Run the full suite with two package lanes | `make test-parallel` |
| Run only the package stage with two lanes | `make test-packages-parallel` |
| Repeat on save until Ctrl-C | `make test-watch` |
| Run the review gate | `make verify` |
| Include commits on the current branch | `make test-changed TEST_BASE=origin/main` |
| Repeat just the completion tests while editing Swift code | `make test-watch TEST_FILE=Packages/MarkdownCore/Tests/MarkdownCoreTests/CompletionEngineTests.swift` |
| Test one app-hosted file | `make test-changed TEST_FILE=AppTests/AppAppearanceTests.swift` |
| Test one preview file | `make test-changed TEST_FILE=preview-src/test/asset-path.test.ts` |
| Check whitespace across the branch and working tree | `make diff-check` |
| Check the Mac acceptance harness | `make test-changed TEST_FILE=IOSAcceptanceTests/Package.swift` |

The `test-plan`, `test-changed` and `test-watch` selector commands accept either option.
`TEST_FILE` selects an existing
repository-relative file and overrides automatic selection. Point it at a
**test file** to keep the same quick check running as you edit its implementation.
Point it at source code to run its owning suite. `TEST_BASE` adds paths changed
since the merge base with a local Git ref. The command does not fetch that ref.
`test-fast` uses the same selector, or forwards `TEST_METHOD` to Xcode when one
hosted XCTest method is the only useful feedback.
When a changed hosted test file has one unambiguous XCTest owner, the selector
automatically forwards its `test...` methods individually. Shared helper files,
multiple-owner files and files without test methods remain conservative.
The local hosted target rejects inherited `XCODE_TEST_PHASE` and
`XCODE_SKIP_TESTS` values before generation. An inherited `XCODE_TEST_TARGETS`
value is also rejected unless a focused target is supplied explicitly on the
`make` command line. The full Mac fallback and hosted bundle build require
`XCODE_TEST_TARGETS` to be unset. CI uses the separate `test-hosted-build` and
`test-hosted-shard` targets for shard controls.
The parallel targets change only the number of package test lanes. Package
builds, signed sandbox probes and the hosted and preview stages keep their
normal ordering. Use plain `make test` when timing-sensitive checks need a
quiet single-lane run.

## What runs

The default input includes staged, unstaged and untracked files, both ends of
a move, and deletions. Ignored files stay out. An empty or prose-only selection
prints a message without launching a test. The local selector treats updates
to `project-reference.md` as documentation. CI keeps its own classification.

| Edited area | Local check |
| --- | --- |
| A Mac package | That package's tests. A recognizable XCTest file selects its classes and extensions. Each run builds the current test products before using `--skip-build`. |
| `App/` | The `PlainsongTests` bundle. The committed preview resources use the preview path below. |
| `AppTests/`, `PerformanceTests/`, `PlainsongUITests/` | Named XCTest classes where possible, otherwise the owning bundle. One hosted action combines selections. Xcode can still build other bundles in the scheme. |
| `preview-src/test/*.test.ts` | The edited Vitest files. A shared helper or deletion runs the preview suite. |
| Preview source or configuration | TypeScript check and preview suite. The committed preview resources also select the preview suite. |
| Swift or TypeScript bridge schemas | PreviewKit and the preview suite. |
| CI or iOS tooling | Existing tooling tests. |
| iOS app, iOS-only packages, preview host or `IOSAcceptanceTests/UI/` | Existing simulator entry points. Supply [an installed destination](ios/build-and-ipa.md) via `IOS_DESTINATION`. |
| Other files under `IOSAcceptanceTests/` | `make ios-acceptance-components` runs the SwiftPM harness on macOS, including in watch mode. No simulator is required. |
| Shared fixtures, root build inputs or unknown paths | Full Mac suite. A Makefile edit also selects the CI tooling tests. |

Within a suite, a source change, test helper, deleted test or unrecognized
test file takes precedence over a class or file filter. A focused run fails
if a requested XCTest class, bundle or Vitest file has no passing case.
Some diagnostics require explicit opt-in. Check the skip reason before enabling
one. For hosted runs, unset CI shard options such as `XCODE_TEST_PHASE` and
`XCODE_SKIP_TESTS`. The full Mac fallback also requires `XCODE_TEST_TARGETS`
to be unset. Fix the first failing step and rerun the selection.

## While the watcher is running

The first run uses the current selection. Later runs use the files saved in each
batch, or the same `TEST_FILE` if supplied. The watcher polls Git about once a
second, groups quick saves and queues another run after edits during a test.
The watcher tracks native and other checks separately. For example, after a
preview failure, fixing just the preview leaves successful hosted tests alone.
The next save retries the failed group, including unfinished checks. Use
`make test-changed` to check the whole diff again after fixing a failure or
switching branches.

The watcher lists full Mac, UI and simulator checks for manual execution.
Other edits in the same batch still trigger their local checks. Hosted unit
tests can launch the app. A package or preview test avoids launching it.

Native Mac steps share `/private/tmp/plainsong-xcodebuild-test.lock`. When the
lock is busy the watcher keeps one request pending while collecting saves
and running preview checks. A grant and a save can arrive together. In that
case, the watcher finishes the combined native selection and releases the
lock before starting preview or iOS tooling. If the grant arrives during one
of those commands, the watcher releases it and queues again after the command.
Ctrl-C also works while queued. Wait time appears separately from execution time.
Do not wrap these targets in another invocation of the same lock. The iOS
entry points acquire it themselves.

See [the local measurements](decisions/2026-12-19-local-test-feedback.md)
for example timings and test counts.

## Before review

Selection gives feedback on the files being edited. It does not follow every
downstream dependency, exercise every sandbox probe, or establish release
performance. Run `make verify` before review. It combines the non-mutating lint,
iOS tooling tests, full Mac test suite, preview TypeScript check,
committed preview bundle check and `make diff-check`. The diff check covers
committed changes from `DIFF_BASE`, the index, the working tree and untracked
files, while excluding literal tab data in the generated preview bundle. Keep
the acceptance manifest, iOS checks and Release measurements up to date when
relevant.

On a quiet Mac, `make test-packages TEST_PACKAGES_JOBS=3` rebuilds the six
packages and runs their tests in three lanes. Use `make test TEST_PACKAGES_JOBS=3`
to include hosted and preview tests too. The builds and sandbox probes stay
serialized. Leave the default at one lane when evaluating timing failures.
[Cold and warm measurements](perf/2026-12-04-ci-package-builds.md) explain why
a shared workspace can help a fresh checkout and cost more on an incremental
build.
