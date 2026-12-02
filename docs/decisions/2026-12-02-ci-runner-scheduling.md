# CI runs two hosted shards at a time on main

The 50 workflow runs sampled on December 2 included 25 CI runs and 25 CodeQL
runs. In five successful first-attempt main runs, the final hosted shard waited
a median 752 seconds after GitHub created the job.
Each shard used about four minutes of runner time. Main now admits two shards
at once, and pull requests retain four. Every code push on main has its own
concurrency group. Documentation merges also run the full suite on main.
The `serial_hosted` dispatch still supports single-runner
diagnostics.

The Sparkle feed self-test needs the pinned Sparkle tools and disposable disk
images. Running it beside the compiler on the same VM produced an attached
disk image at the end of run 46874511418. The required `appcast` job runs on a
separate VM. It checks out only the manifest at the project's locked Sparkle
revision. SwiftPM fetches and verifies its binary distribution in about eight
seconds and retries once on failure. The short download gets no dedicated cache.
The hosted build can start immediately and omits the editor's compiler index.
Together with `packages` these jobs request three macOS slots at startup, so
two full runs starting together may wait for one of the account's five slots.

One unchanged control ran the `gate` shard for 309 seconds, including 22 seconds
in `ExportPDFWideRunsAppTests`. The `search` shard finished in 214 seconds.
`search` now owns that class and the `app` catch-all still excludes it.
The package build and the test lanes report as separate Actions steps. After the
full WorkspaceKit suite passes, the two signed sandbox probes reuse its products.
Their standalone commands still prepare and check WorkspaceKit.

Cache inventory at collection was 10,348,921,746 bytes. Seven SwiftPM entries
of roughly 1.4 GB each dominated that inventory. Pull requests restore SwiftPM
and Xcode caches. Main and manual measurement runs can seed them. The npm
download cache stays with `setup-node`. The shipped license, XcodeGen input,
test manifests and retained evidence trigger validation. PRs confined to
README files or documentation prose skip the test machines and CodeQL. The
four Ubuntu analyses reuse the same path decision and preserve their SARIF
language categories. The standalone CodeQL schedule and dispatch still work.
The required `build-and-test` check still reports on each pull request.

## Baseline measurements

[`2026-12-02-actions-jobs.tsv`](../perf/2026-12-02-actions-jobs.tsv) covers
all 53 attempts. It records 320 executions, 22 entries with no runner steps
and 20 results carried forward by failed-job reruns. Each row includes GitHub
run and job IDs. Times are seconds. `upstream_s` measures the wait before job
creation. `queue_s` starts at job creation, so a matrix concurrency limit also
counts toward queue time. `test_or_check_s` uses outer XCTest suite intervals,
the build-to-test boundary from the package logs, or the named validation
steps for lint, preview, CodeQL and the aggregate. `prep_overhead_s` accounts
for the rest of runner time, including teardown. Parallel jobs overlap.

| Successful first attempts | Runs | Median elapsed | 90th percentile |
| --- | ---: | ---: | ---: |
| Full PR CI | 12 | 12m 04.5s | 15m 35s |
| Main CI | 5 | 21m 58s | 32m 18s |
| Docs-only PR CI | 4 | 13s | 23s |

An unchanged-base dispatch with the PR matrix took 10m 06s. Its hosted build
took 277s and its packages job took 415s. The first optimization run brought
the hosted build to 142s but finished in 10m 30s. Its new cache schema missed
and the package build and tests took 571s. The migration trial reused the
existing exact dependency cache. The workflow now restores compiled products
only from the same architecture and Xcode build, even on a dependency-key miss.
The first run without a compatible v4 entry builds from scratch. Main saves the
new archive after the tests and trims its compiler indexes before upload.

During run 46873371782 all four shards received the same artifact digest but
its Zstandard frame failed checksum verification, including after a separate
local download. The producer now writes a tar and its SHA-256. The artifact
service compresses them once and each consumer verifies the extracted tar
before running XCTest. The tar retains bundle symlinks and executable modes.
