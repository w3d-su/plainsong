# Workspace directory scan and cancellation

The macOS Files scanner prepares the root's UTF-8 prefix once per scan and reuses each leaf name for filtering and anchored inspection. The compatibility snapshot API still standardizes its input. The authority-bearing API uses the original spelling. Both run on the structured utility task that captures the root authority. A cancellation observed by its filesystem operations now reaches async callers as `CancellationError`.

## Release scan times

The baseline was `e9eb49d3`. Seven real directory layouts were scanned through the compatibility API and three capture modes (all entries, default pruning, and pruning with retained paths). Each median uses the last three of four complete scans in each of four processes per revision. Launch order alternated. The timer ends when the scan returns its snapshot.

| Directory and capture mode | Returned entries | Baseline ms | Candidate ms |
| --- | ---: | ---: | ---: |
| Flat, all entries | 2,013 | 34.86 | 28.98 |
| Nested, all entries | 2,079 | 51.53 | 44.36 |
| Website, generated directories pruned | 710 | 18.65 | 16.68 |
| 8,192 dot files, all entries | 4 | 51.88 | 52.46 |

The baseline and candidate emitted 24,084 matching rows across the 28 combinations. The comparison included the raw UTF-8 path, enumeration order, kind, timestamp, file identity and mutation expectation. In 144 timed cancellations per revision, the baseline surfaced a filesystem-specific cancellation 42 times. The candidate returned `CancellationError` in all 144 attempts.

An alternative that delegated hidden-file skipping to the enumerator completed an 8,192-dot-file scan in 21.76 ms. With only 16,384 hidden files, cancelling 2 ms into enumeration then took a median 43.03 ms to return, versus 0.13 ms on the baseline. The selected implementation keeps per-entry cancellation checks.

Run the repository's existing website fixture against both revisions in Release with the following command. It creates 800 Markdown files and 4,000 JavaScript files, warms both pruning modes, and prints the sample directory for independent inspection.

```sh
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock bash docs/evidence/2026-12-08-directory-scan/replay.sh
```
