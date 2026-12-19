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

## Alternatives

Running the full suite after every save ties feedback to the slowest bundle
and interrupts work with UI automation. Reusing an old test binary without
checking for build changes can hide a regression. Increasing global
parallelism can affect local timing budgets. The local workflow leaves those
defaults alone and requires a passing case from each requested test class,
bundle or preview file.
