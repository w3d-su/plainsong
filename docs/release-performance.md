# Release performance gates

Measure the Release build at the candidate revision and record the configuration, workload, samples and revision in a dated performance entry. A typing latency regression blocks the PR even if the candidate still fits the absolute budget or adds a feature. Compare the same workload on the baseline and the candidate. Missing evidence leaves a gate open.

| Metric | Acceptance measurement | Strict upper bound |
| --- | --- | --- |
| Typing | Keystroke to screen. Handler duration, layout commit and the following display refresh are diagnostic measurements. | 16 ms |
| Highlight | Visible-range-first highlight completion after an edit. | 50 ms |
| Preview | Render of a 100 KB document, excluding the 150 ms debounce. | 100 ms |
| Open | First paint of an editable 500 KB Markdown document. Counts may be pending and highlighting may stream in. Verify that immediate edits and document switching preserve the edited source and eventually publish counts. | 300 ms |
| Memory | Plainsong host RSS with eight warm sessions and two settled live WKWebViews. Record OS-managed helper RSS separately. | 400 MB |

The [machine-readable thresholds and workloads](release-performance.json) use `sessions` for the number of warm sessions and `webViews` for the number of live WKWebViews. The [iOS probe](ios/performance-probe.md) describes physical-device evidence and the limits of its timing measurements.

The [performance archive](perf-log.md), [daily interaction measurements](perf/2026-12-01-daily-interaction-latency.md) and [large-file opening evidence](perf/2026-11-18-large-file-open.md) preserve the measurement context used in the release-policy trial.
