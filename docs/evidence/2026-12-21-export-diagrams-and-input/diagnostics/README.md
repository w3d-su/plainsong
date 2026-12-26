# Short PDF diagnostics

These probes change the host or the input schedule. They are **excluded** from the [paired Release comparison](../comparison/) and E9. Runs use the M1 Pro and the same short PDF, full HTML and English editor as the pilot. Some ran under high load. The first launch of the offset sweep overlapped front-end tests, so the entire first eight-launch group was also repeated. Both sets are included. Reading the cursor clock, observing the worker, logging, and polling WindowServer perturb timings.

## Reproduce

From the repository root with the original Git objects available, run the following commands. Use new destinations. The first five comparisons verify the archived numeric traces offline.

```sh
diag=docs/evidence/2026-12-21-export-diagrams-and-input/diagnostics
python3 -B "$diag/report.py" | diff - "$diag/summary.tsv"
python3 -B "$diag/windows.py" | diff - "$diag/windows.tsv"
python3 -B "$diag/windows.py" shutdown | diff - "$diag/shutdown.tsv"
python3 -B "$diag/teardown.py" | diff - "$diag/teardown.tsv"
python3 -B "$diag/cores.py" | diff - "$diag/cores.tsv"
python3 -B "$diag/prepare.py" sweep /tmp/plainsong-local-sweep
python3 -B "$diag/prepare.py" shutdown /tmp/plainsong-local-shutdown
```

The preparer uses the [pinned harness](../../2026-12-15-pdf-export-input/compare.py) to rebuild the input from main `5afbfd3f`. It applies the pilot's production patch, verifies and copies the identical committed preview bundle, then applies successive diagnostic patches through the requested layer. No patch belongs in the shipping app. Build from that disposable source only. Under the shared Xcode test lock, use the same Release PerformanceTests build settings as the comparison, then repeat the following case in separate processes with `test-without-building`.

```sh
export TEST_RUNNER_PLAINSONG_EXPORT_INPUT=1 TEST_RUNNER_PLAINSONG_FULL_PDF=0
export TEST_RUNNER_PLAINSONG_LAB_MODE=skip TEST_RUNNER_PLAINSONG_SWEEP=40
xcodebuild -xctestrun ../DD/Build/Products/PerformanceTests*.xctestrun \
  -destination platform=macOS,arch=arm64 -parallel-testing-enabled NO \
  -jobs 4 -derivedDataPath ../DD test-without-building \
  -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testReturnAndBackspaceDuringExport
```

Use only the synthetic fixture. The phase layer temporarily forwards helper stderr to the test log to record phase times. Neither stderr nor machine paths appear in these archives. Each row has a hash of the original test stdout and the relevant samples. [Products](products.json) identifies the binaries. Identical launch numbers in the sweep restart at each group of eight. Within each compressed JSON file the original mode and offset sequence is in array order.

## Layers and readings

* `base` is the paired pilot. It starts a background ubiquity query and joins before the artifact observer. The final shipping code accounts for joining after the observer, including any wait in the reported publication interval.
* `diagnostic` adds host thread counters and times the original cursor call by exchanging and restoring the class method in a test process. It checks one call on Return and none on Backspace. `activity` combines user-initiated and latency-critical host activity. `initiated` requests only the former. `user` and `utility` change only the child process QoS. `normal` is the pilot policy.
* `phase` records absolute uptime nanoseconds for launch, request, AppKit, controller construction and Return. `lazy` moves explicit AppKit initialization to after receiving the request. `lazyUser` also changes QoS. `skip` omits explicit initialization.
* `cold` checks actual AppKit activation policy after controller creation. `preflight` joins preparation before launching, and `preSkip` also omits explicit initialization.
* `sweep` varies the first key from 8 through 80 ms in 8 ms steps. Each mode used all ten offsets, with the same 80 ms stride. `repeat` is the extra group at 40 and 64 ms. The 40 ms idle control never moves.
* `lifetime` records teardown and pipe times. A detached process-local probe queries only the test window ID about every 3 ms, keeping the count and the intervals taking more than 1 ms. It captures no window contents. `directExit` is the same as `skip` with a diagnostic immediate exit after invalidation. It does not run normal process exit handlers. [Window observations](windows.tsv) include the number of cursor calls taking at least 1 ms and how many intersected a slow window query. Overlap supports a shared wait but cannot identify a private system mechanism.

* `shutdown` crosses two choices on top of `skip`. In `drain` a one-shot main run loop observer waits until the loop is about to wait. In `terminate` AppKit handles application termination. `drainTerminate` combines both. The same four modes run at eight starting offsets (40, 56, 24, 72, 8, 64, 16 and 32 ms), rotating the order. The diagnostic keeps polling for 50 ms after the test operation. The original completion timestamp and input cutoff do not change. The [shutdown table](shutdown.tsv) reports the longest slow query intersecting the interval from the exit call to 45 ms later and, separately, from the end of the render function through that same endpoint. The latter includes any pause shifted earlier by waiting for the run loop. A zero indicates no query over 1 ms in that interval. `drainMs` measures from the end of rendering and invalidation to the exit call. `notifyMs` measures from there to the parent process termination callback. All probes retain the successful-exit requirement.

The [teardown comparison](teardown.tsv) separates operations with input (`pdf-keys`, `html-keys`) from the second export in each format without input (`pdf`, `html`). It pools eight runs of each format per mode. These are descriptive observations. The exports without typing always occur later.

`lab prepare` records start, end, and the main-thread flag. `lab join` records start and end. `lab key` adds call count, cursor wall time, performance/efficiency cluster timing, instructions and view work to the paired probe's key rows. Times in the summaries are ms. The first key and sustained keys from index two through the last deadline strictly before each operation finished are separate. Hosted time starts at dispatch, total starts at the scheduled deadline. The p95 is the empirical nearest rank.
