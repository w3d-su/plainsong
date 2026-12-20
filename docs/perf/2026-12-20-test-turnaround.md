# Local package and search acceptance test times

Measured December 19–20, 2026 on an 8-core Apple M1 Pro with 16 GiB of RAM,
macOS 27.0 (26A428), Xcode 27.0 (27A5194q), Swift 6.4 and XcodeGen 2.46.
These Debug experiments used `7746177f` as the baseline. The local time limits
stayed enabled. Timing began after the Mac test lock was acquired.

## Package tests

Each warm SwiftPM command included incremental builds of all six packages, the
test lanes, tooling and both signed sandbox probes. The trials ran in the order
A, B, C, C, B, A in one checkout, with a separate build after changing the sampler.

| Configuration | First (s) | Second (s) | Median (s) |
| --- | ---: | ---: | ---: |
| A. `make test-packages` | 253.474 | 255.173 | 254.324 |
| B. `make test-packages TEST_PACKAGES_JOBS=2` | 169.291 | 165.767 | 167.529 |
| C. B with both grain extrema computed once per range | 116.050 | 113.889 | 114.970 |

These trials preceded the new regression tests. Each had the same 2,076 named
XCTest outcomes, including 11 skips. The sampler produced identical rendered
color sets for 12 backdrops. With four overlays per backdrop, all 192 luminance
bounds matched bit for bit.

The new `make test-packages-parallel` selects two lanes. On this Mac, three
lanes gave little additional benefit and two earlier three-lane experiments
exceeded a 50 ms timing limit. Use the single-lane default to check timing
without competing package tests.

## Editor Find and Workspace Search

The seven methods in `EditorFindAcceptanceTests` and
`WorkspaceSearchAcceptanceTests` ran through the hosted UI runner. The two
baseline sums of XCTest durations were 356.803 and 348.070 seconds. A prototype
checked that the element existed and satisfied the original predicate before
starting either wait. A diagnostic run took 218.325 seconds. In that run, 65 of
67 checks already matched. The other two took the original wait path.

With diagnostics removed, the prototype took 219.699 seconds and all seven
methods passed. That is 37.66% below the baseline median. Each run also
verified input source and pasteboard restoration. This measures the prototype
in the five call sites before the check moved into the shared test helper.

The UI figures exclude compilation and runner startup. The package and UI
measurements cover separate stages. Parallel CI jobs and queue time determine
how much of a change reaches the end of a pull request run.

## Checks on the implementation

The first `make test-packages-parallel` took 220.443 seconds with EditorKit
already built. The same command with `SHARED_PACKAGE_BUILD=1` and a fresh
workspace took 215.483 seconds. These runs had different starting caches.
Both retained the 2,076 original outcomes, passed the new exhaustive tile
fixture, ran 135 tooling tests and passed both signed probes.

The five new state-wait tests passed in isolation. The local UI runner timed
out while enabling automation before executing any test, so the prototype
numbers above are the only local UI comparison.
