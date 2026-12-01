# Typing latency after splitting the macOS editor coordinator

On November 28, 2026, the hosted editor met the 16 ms typing budget before and
after the refactor on an Apple M1 Pro with 16 GB of RAM, macOS 27.0 (26A428)
and Xcode 27.0 (27A5194q), using the Debug configuration.

| Operation on `Fixtures/large-1mb.md` | Before | After |
| --- | ---: | ---: |
| Ordinary insertion | 11.148 ms | 7.159 ms |
| Re-entrant paired insertion | 6.228 ms | 6.023 ms |
| Maximum across three Zhuyin composition updates and the commit | 12.171 ms | 7.292 ms |

Both builds used the working tree based on `d9851d6c36be8f64073b5be9f9471f0f4cc03e03`.
The baseline executable was built before editing the coordinator. The candidate
included the coordinator split. Each build ran the same test once. The timer
starts before the AppKit input operation and stops after the scheduled SwiftUI
update settles. The test also checks that the native buffer matches the session
and that the editor performs zero instrumented full-source comparisons.
A second candidate run during the full hosted suite measured 6.477 ms for
ordinary insertion, 5.321 ms for paired insertion and 8.299 ms for marked text.
Both candidate runs passed. A single baseline run is insufficient to estimate
a speedup.

On December 1, 2026, the split was moved onto `origin/main` at
`c5864786b714`. On the same machine, one run of the same test measured
7.757 ms for ordinary insertion, 5.820 ms for paired insertion and 6.915 ms
for marked text. The load average was between 15 and 18, and the test passed.

```sh
make generate
xcodebuild -project Plainsong.xcodeproj -scheme Plainsong -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -onlyUsePackageVersionsFromResolvedFile \
  -parallel-testing-enabled NO \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
  test
```
