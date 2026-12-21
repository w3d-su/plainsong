# Select local tests by changed file and keep full validation before review

An edit to one test can be checked in seconds. A complete run also builds
unrelated packages, launches the app and drives the UI. Use the [local
commands](../local-testing.md) to see the selected checks, run them once or
repeat them on save. The existing review and CI checks stay in place.

The selector starts from Git paths. Implementation edits run their owning
suite. An explicit test file can keep feedback focused while that
implementation changes. The watcher combines rapid saves, retains edits made
during a run, and leaves full, UI and simulator checks for manual execution.
It keeps the build and its test invocation together under the Mac test lock.
When another worktree holds that lock, polling can repeatedly lose to newer
requests. One blocking request waits in a worker thread while the foreground
handles saves and preview tests. When the lock becomes available, the
foreground combines pending native edits and releases the lock after that
batch. If a preview or iOS tooling command is already running, the worker
releases the lock and waits for the command to finish before queuing again.
Separate retry lists keep a failed group from repeating unrelated checks.

## Measurements on December 19, 2026

These are warm wall times on an 8-core M1 Pro with 16 GB of memory at
`7746177f`, with only local tooling and documentation edits. The Mac was
shared with other work. Counts are passing cases. Times exclude waiting
for the lock and watching for file changes.

| Scope | Runs in seconds | Median | Cases |
| --- | --- | ---: | ---: |
| All MarkdownCore tests | 34.742, 35.095 | 34.92 s | 560 |
| `CompletionEngineTests.swift` | 3.057, 2.276, 3.429 | 3.06 s | 20 |
| All preview tests | 12.146, 9.431, 9.157 | 9.43 s | 301 |
| `glass-themes.test.ts` | 1.060, 0.943, 0.938 | 0.94 s | 8 |

Each Swift sample used the runner's incremental build and test steps inside
one shared lock. The 20 selected test names and outcomes matched the
corresponding cases in both full runs. The first MarkdownCore build took
30.07 s with dependencies cached. Preview measurements alternated
`make test-preview` and `make test-changed TEST_FILE=preview-src/test/glass-themes.test.ts`
in the order ABBAAB. These savings come from running fewer cases during
development. They do not estimate a speedup for `make test`.

## Running the same six packages

With the same prebuilt test products, `make run-package-tests` took 235.88 s
with one lane and 154.03 s with three lanes (medians). That saved 81.85 s
or 34.7% in the package test stage. The four runs set
`TEST_PACKAGES_JOBS` to 1, 3, 3 and 1 in that order and took 240.559, 154.150,
153.904 and 231.198 s. All four recorded the same 2,076 XCTest names and
outcomes (2,065 passed, 11 skipped). Tooling and both sandbox probes passed
each time. Machine load varied, and these times exclude the builds, hosted
tests and preview suite.

After an edit, use `make test-packages TEST_PACKAGES_JOBS=3` on a quiet Mac
to rebuild before running the tests. Leave the default of one lane in place
when investigating timing failures.

## Alternatives

Running the full suite after every save ties feedback to the slowest bundle
and interrupts work with UI automation. Reusing an old test binary without
checking for build changes can hide a regression. Increasing global
parallelism can affect local timing budgets. The local workflow leaves those
defaults alone and requires a passing case from each requested test class,
bundle or preview file.
