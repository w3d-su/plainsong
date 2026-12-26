# Review measurements for PR #396

The [report](../../perf/2026-12-19-export-review.md) describes the workload,
test exceptions and interpretation. Each completed series retains the exact
revision, build options, binary and log hashes, test source hashes, launch
order and pre-launch loads in `manifest.json`. The `pdf` arm denotes the
candidate for **both** products. Directories named `base-*` use the original review
base. Directories named `merged-*` compare a newer main revision and its clean
local Git merge tree with the same candidate. No merge was published.

The replay uses the pinned [#394 driver](../2026-12-15-pdf-export-input/README.md).
All series use Xcode's standard launcher. The same signed binaries were
reused across sizes within each comparison. Check the `app`, `test`,
`helper` and `helperText` digests in each pair of manifests.
`samples.txt.gz` contains the normalized timing records, including the
temporary test host path. There are no source documents or system logs
in the archives.

Run these commands from the repository root after fetching the supporting
history listed in the driver's README. Any mismatch fails the check.

```sh
set -eu
folder=docs/evidence/2026-12-15-pdf-export-input
data=docs/evidence/2026-12-19-export-review
python3 -B "$folder/selftest.py"
for archive in "$data"/*/samples.txt.gz
do
    dir=$(dirname "$archive")
    python3 -B "$folder/compare.py" --summarize "$archive" | cmp - "$dir/summary.tsv"
    python3 -B "$folder/compare.py" --matched "$archive" | cmp - "$dir/matched.tsv"
done
```

`tests.json` records the local test selection, counts and the large PDF
page result. The [shipping checks](../2026-12-16-export-review/release.json)
use the separate universal stripped build. The Release test hosts keep
their symbols for XCTest linking.

## Same-document cancellation

`same-document.log.gz` retains only the two complete `E9 TYPING JSON`
records from the unchanged Release test. `same-document.json` summarizes
the gates and lists the interval between the first insertion starting
and the operation reporting completion. Subtract the first key's
`scheduledMilliseconds` and `startDelayMilliseconds` from the round's
`exportFinishedMilliseconds` to reproduce that interval. It includes
synchronous handling and cleanup. The renderer may have exited earlier.

```sh
out=$(mktemp -d)
gzip -dc "$data/same-document.log.gz" > "$out/typing.log"
python3 -I docs/evidence/export-e9-typing-analysis.py "$out/typing.log"
```

## Supplemental cross-document control

The original E9 probe is expected to cancel as soon as an edit changes
the exported revision. For a separate sustained workload, use
`two-documents.patch` in a disposable copy at `ca95c8b4`. It changes
only the two test files that select the exporting document and verify
the result. It leaves the shipping code, original E9 summaries, thresholds,
jitter, round count and fixture unchanged. Both windows start with the same
1 MB Markdown fixture. The editing window keeps focus while the other
window exports. The check requires the expected file prefix and 1,274
omissions, exact edits in the typing window and unchanged source in the
exporting window. Here `fenceHeld` describes successful, unaffected
publication in the other window. In the original probe it describes
cancellation without publication. Keep their results separate.

The [receipt](two-documents.json) summarizes the [two raw records](two-documents.log.gz).
`archiveRevision` names the source copied into the disposable tree. The
enclosing checkout advanced between compilation and the measured launch.
The script reads that checkout with `git rev-parse`, so the receipt records
both checkout IDs separately. The 1,095 files under `App`, `Packages` and
`Fixtures` together with `project.yml` and the E9 runner matched the archive.
Applying the published patch reproduced the measured `PerformanceTests`
tree. The smoke build used no measurement rounds. Earlier admission
attempts stopped before any test ran.

`recordsSHA256` covers both complete decompressed JSON lines, including
the E9 prefixes and newlines. `logSHA256` covers the original local Xcode
log, which contains machine paths and stays private. Use the same
position-matched analysis for the two-document case.

```sh
out=$(mktemp -d)
gzip -dc "$data/two-documents.log.gz" > "$out/typing.log"
shasum -a 256 "$out/typing.log" "$data/two-documents.patch"
python3 -I docs/evidence/export-e9-typing-analysis.py "$out/typing.log"
```

Run the following in a clean disposable checkout containing the evidence.
Keep the patch outside the test source tree when checking out the measured
revision. A build-only smoke invocation prepares the binaries. The measured
invocation uses the full 16 rounds per product.

```sh
patch=$(mktemp)
cp docs/evidence/2026-12-19-export-review/two-documents.patch "$patch"
git switch --detach ca95c8b4f8eb35a1b951edc8231a1ddff96b4629
git apply --check "$patch"
git apply "$patch"
export PLAINSONG_XCODEBUILD_LOCK=/private/tmp/plainsong-xcodebuild-test.lock
export PLAINSONG_E9_BUILD_ROOT=$(mktemp -d)
export PLAINSONG_E9_EVIDENCE_ROOT=$(mktemp -d)
export PLAINSONG_MAX_LOAD=14
Scripts/run-export-html-e9.sh --smoke --build-only Release
Scripts/run-export-html-e9.sh --typing Release
```
