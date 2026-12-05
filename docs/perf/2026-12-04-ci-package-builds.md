# macOS CI scheduling and package build measurements

## Hosted shard scheduling

On December 4, 2026 (Taipei), two sequential GitHub Actions dispatches ran the
published workflow on `d0ea930b3f3796d6d9fd310dc242c1754bd33e3c` (PR #331).
The four shard definitions, compiler settings and sources were identical. The
only changed input was `serial_hosted=true` versus `main_pacing=true`.

| Measurement | Serial, run `47173331125` | Two concurrent, run `47177249319` |
| --- | ---: | ---: |
| Workflow creation to completion | 20m 21s | 14m 03s |
| First shard start to final shard finish | 16m 00s | 8m 46s |
| Sum of macOS job durations | 25m 38s | 30m 18s |

Comparing the full multiset of XCTest identifiers and outcomes produced an
exact match on both runs. Hosted had 1,288 passes and 25 skips. Packages had
1,825 passes and 11 skips. Both preview runs passed 266 tests. This comparison
measures the scheduling change on #331. Actual runner supply varies. These
dispatches did not execute the local package-workspace changes.

## Package build comparison

On an Apple M1 Pro with macOS 27.0 and Xcode 27.0 (`27A5194q`), both variants
ran at `f917ff5d2e183aa3707fec80e758b23ec832b1e1` in the same checkout.
The product sources, package manifests, dependency pins and test sources were
identical. CI used three test lanes. Timings include dependency resolution,
project generation, the tooling lane and both signed sandbox probes. Dependency
download caches were available to both variants. A cold run started with empty
build products; warm runs reused only their own prior products.

Run `CI=true make test-packages TEST_PACKAGES_JOBS=3 SHARED_PACKAGE_BUILD=0`
for standalone SwiftPM, then use `SHARED_PACKAGE_BUILD=1` for the shared Xcode
workspace. The timed cold comparison ran the shared build first. Build time ends
when the three execution lanes start. The shared run compiled one
`ExactSourceReconciliation.o`, down from one in each of the six standalone
build directories.

| Measurement | Standalone | Shared workspace |
| --- | ---: | ---: |
| Cold build phase | 175.251 s | 50.773 s |
| Cold packages target | 286.882 s | 168.281 s |
| Warm build phase | 9.528 s | 13.360 s |
| Warm packages target | 107.352 s | 134.893 s |

Each of the four runs executed 1,847 distinct named cases and 1,921 total XCTest
invocations, including the export probe's 74-case repeat. All identifiers,
outcomes and repeat counts also matched the unmodified main push
`47171914953` at `f917ff5d`, with 1,909 passes and 12 skips. Both signed probes
completed. These measurements count executed tests and their outcomes. PR #331
runs the export probe after its prerequisite cases have passed in the WorkspaceKit
lane, so its expected inventory for these sources is 1,847 invocations.

The shared build saved 118.601 seconds on the cold packages target. Standalone
SwiftPM finished the fully warm target 27.541 seconds sooner. CI uses the
shared build on fresh runners. The local default retains the standalone path.
The earlier exploratory cold pair took 256.76 and 254.56 seconds before the
final shared-build compiler-index setting. Host load varied between runs.
Each final configuration has one cold and one warm sample.

The warm shared run continued through `CI=true make test`. It passed the two
sandbox probes, 1,326 named hosted cases (1,304 passes, 22 skips) and 275 preview
tests. All 1,326 hosted identifiers also appeared on the macOS 15 main runner.
Six hosted cases switched between pass and skip across the two OS versions.
The same-runner scheduling comparison above had identical outcomes. The local
workflow tooling suite passed 48 tests, including document classification,
test-target discovery and dependency-pin validation.

## Documentation-only push replay

The integrated workflow was replayed locally against the parent and resulting
tree of the main squash merge for PR #316 (`f99850de` to `dee8755f`). All three
changed paths were documentation. The workflow's classifier step emitted
`docs_only=true`. The job conditions skipped lint, preview, packages, appcast,
hosted build, hosted shards and CodeQL. The required `build-and-test` shell
step passed with those results. The same gate rejected skipped jobs when given
`docs_only=false`. Replaying the main push for #336 (`d3997b56` to `f917ff5d`)
produced `docs_only=false`.
