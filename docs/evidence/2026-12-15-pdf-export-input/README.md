# PDF input replay

Run from the repository root on an Apple Silicon Mac. The script extracts the
driver and parser from the exact Git objects used by [G](https://github.com/w3d-su/plainsong/pull/394).
Fetch the supporting PR histories if the objects are absent.

```sh
git fetch origin refs/pull/384/head refs/pull/390/head refs/pull/394/head
folder=docs/evidence/2026-12-15-pdf-export-input
python3 -B "$folder/selftest.py"
candidate=c07be7735fb3b92ff0afdf8fc61ab14b6a0155f5
python3 -B -u "$folder/compare.py" --compare "$candidate"
python3 -B -u "$folder/compare.py" --compare "$candidate" --full-pdf
```

Use `--packages` with an existing Xcode `SourcePackages` directory to clone
the pinned dependency checkouts on APFS. `--full-pdf` selects the complete
1,048,962-byte Markdown fixture for both exports. The short series uses
132,076 bytes for PDF and the full file for HTML. `--scratch` sets the parent
of the temporary build and retained logs. The script prints that directory
when it acquires the shared Xcode test lock.

The review replay also accepts `--max-load N` to bound the one-minute load
at each launch. The pinned admission check times out after two minutes.
The paired measurements use Xcode's normal test launcher.
The manifest records the load ceiling. App startup and the work being
measured can still push load above it after admission.

When the target branch moves, `--integrate-main REV` compares that revision
with its clean Git merge tree including the candidate. This optional mode
requires `git merge-tree --write-tree`. It records the reviewed merge base,
both commits and the tree hash. It rejects conflicts, a different merge base,
changed package pins, package declarations or changed fixtures in the new
base. Apply only the Mac app, packages and project definition to the pinned
harness on both sides. Keep the original test inputs even if the target
branch has added other performance tests. No branch or index is updated.

The [revised E9 command](../../decisions/2026-12-20-export-render-and-typing.md)
changes five files under `PerformanceTests`. Only those five may differ
on the candidate. They stay out of the overlay. The paired replay checks the
entire set of Swift test paths and their digests after each build, including
the original pinned E9 sources. Changes to any other test, fixture or package
pin still fail admission.

## Controls

`startup.json` contains the first PDF operation in two instrumented launches
at `c8eda469`. The `phases` values are milliseconds from the start of the
operation on the system uptime clock. `webviewBegin` and `webviewEnd` bracket
construction. `loadBegin` precedes the initial preview load and `controllerReady`
marks the return from the factory. `filenameBegin` and `filenameEnd` surround
the asynchronous wait including resumption on the main actor. Each `resume`
and `updated` pair brackets the hosted edit and view update. The separate
`firstPair` rows include `displayIfNeeded`. Diagnostic prints and sampling are
absent from the paired runs.

`compare.py` applies the published changes between G's base and the specified
main revision to both builds. It applies the candidate's app, package and
project changes only to the second build. It verifies the fixture, dependency
pins, test sources, build receipts, executable identities, test plan and named
XCTest result. The candidate must also compile an optimized renderer, embed
it with exactly the two inheritance entitlements and preserve its file and
text-section hashes across launches. The same 38 test sources run on both sides. The sole adjustment
to G's probe also accepts the child controller's original render timestamps.
The main build has an unused observer slot for source compatibility. The
app's receipt time never substitutes for WebKit dispatch or completion.
For an export without typing, the parser on both sides also accepts a
positive CPU total with zero main-loop intervals reaching G's 2 ms trace
cutoff. A dash denotes an absent interval maximum. Key counts, deadlines,
display times and export validation follow G unchanged.
`selftest.py` uses G's historical measurements to check byte-for-byte summary
parity, empty solo intervals, and rejection of missing inputs or receipts. Its
temporary controls do not enter the measured series.

Eight fresh processes run in ABBA BAAB order. Every launch runs paced and
idle input controls, PDF with and without typing, then HTML with and without
typing. The first Return is due 40 ms after invoking export, then Backspace
at 120 ms. Pairs continue every 160 ms until at least 32 keys have run and
the export has finished. G checks the editor's selection, revision and final
contents, successful file production and the exact expected image omissions.
Active input statistics include only deadlines before the matching export
finished. The first pair always uses the same two deadlines in every launch.
Host CPU measurements exclude work in the renderer and WebKit processes.

To recheck the summary of a retained series, point `--summarize` at its
`samples.txt.gz` and compare stdout with the corresponding `summary.tsv`.

```sh
for series in short full
do
    python3 -B "$folder/compare.py" --summarize "$folder/$series/samples.txt.gz" |
        diff -u "$folder/$series/summary.tsv" -
done
```

For the sustained comparison, `--matched path/to/samples.txt.gz` prints
the statistics for each adjacent pair and their pooled keys. It drops the
initial Return and Backspace, then compares only scheduled deadlines before
the earlier of the two export completions in that pair. This avoids giving
one arm extra late inputs solely because its export ran longer. Check the
unmatched tail separately in the full active-input report. The two reports
use the same validated records and nearest-rank percentiles.

## Non-test renderer

Build a local arm64 Release app without running tests or enabling updates.
`check-helper.py` verifies the app, renderer and renderer entitlements. It
copies the renderer and bundled preview into a disposable sandboxed parent,
locally signs only that parent with an ad hoc identity and checks the
renderer hash again. The original app and its nested executable stay intact.

```sh
make generate
derived=$(mktemp -d)
xcodebuild -project Plainsong.xcodeproj -scheme Plainsong -configuration Release \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO \
  PLAINSONG_STRIP_SHIPPED_BINARY=YES PLAINSONG_UPDATES_ENABLED=NO build
python3 -B "$folder/check-helper.py" "$derived/Build/Products/Release/Plainsong.app"
python3 -B "$folder/check-helper.py" "$derived/Build/Products/Release/Plainsong.app" --profile
```

The parent sends the same short Markdown document four times. Runs one and
four supply only `TMPDIR`. Runs two and three also supply the sandbox home
used by the app. Both normal launches must return revision 11, zero omitted
images and the declared number of PDF bytes with a header and an end marker.
The two controls may succeed on other OS versions. Their local rule-store
errors explain the environment choice. A fresh PDF may have different
timestamps and metadata, so byte hashes identify receipts and carry no
cross-run equality requirement. This exercise covers the local renderer.
Distribution signing, notarization and user-granted file access need separate
release or device checks.

The current probe reads the mandatory `ready.version` for both products.
Use the script at the historical revision for renderers built before that
field was added. With `--slow-render` the disposable copy holds the first JS
render for 2.5 seconds. Both HTML and PDF must carry revision 11 and a
complete payload even when the 2-second dispatch watchdog released timing.
Two negative controls return no artifact bytes. The first renders a different
version with the same ID after the dispatch watchdog fires. The second delays
a valid render for 16 seconds. The test keeps the signed renderer and the
15-second export timeout intact.

`--profile` runs the same executable with the short and full fixtures in
short, full, full, short order. Each fresh parent waits for one renderer,
reads `getrusage(RUSAGE_CHILDREN)` and records its CPU time in milliseconds
and peak resident bytes. Each fixture has an empty asset grant. The check
requires the same image omission counts as the scheduled experiment. The
renderer runs alone without typing, a file destination or the editor. These
samples exclude independent WebKit services and cannot measure the peak
of the whole app or its incremental memory cost relative to `main`.

For the parent-death control, pass `--parent-exit` to `check-helper.py`.
The probe verifies its idle renderer still belongs to the disposable host
after two seconds, terminates that host, keeps the input pipe open and
waits at most five seconds for EOF and removal of the child process.
Run it against a build with the parent monitor.

Use `--offline` to exercise WebKit's content rule in the isolated renderer.
The normal Markdown pipeline drops raw image tags. This separate probe
changes only the bootstrap in the disposable preview copy, leaving its
content security policy and the renderer binary intact. It starts an
HTTPS image load against a loopback TCP recorder that closes every
connection. Only the image's error event loads the real preview bundle.
Require both a complete PDF and a complete HTML document with no connection
to the recorder. Before and after these exports, an unfiltered WebKit view
in the same sandboxed parent must reach the recorder using the same page
and send the ready message. The recorder counts TCP connections, including
retries, without serving content.
