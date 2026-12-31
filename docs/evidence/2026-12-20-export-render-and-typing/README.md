# Reproduce the export review checks

The [measurement report](../../perf/2026-12-20-export-render-and-typing.md)
summarizes the results. The [decision](../../decisions/2026-12-20-export-render-and-typing.md)
explains the two distinct typing workloads, the revision check and the scope of
the macOS 27 workaround. The measurements used a local tree based on
`489175a492a57ec47fc6bf2f332014f70378c96f`. Use a checkout containing the
review patch to repeat the checks. Run commands from the project root.

## Identify the build

The release receipt identifies the candidate by a SHA-256 digest of Git tree
entries. This excludes reports, generated projects and machine-specific paths.
For a clean checkout, compute it with the following command.

```sh
git ls-tree -r HEAD -- App AppIOS Packages/PreviewKit/Sources project.yml Package.resolved | shasum -a 256
```

The same digest should describe the recorded production sources, including
the independent iOS call site. A rebuilt executable can have a different UUID
and signature. Validate each build against its own dSYMs and checksums.

## Late completion and two refusal controls

```sh
PLAINSONG_UNSIGNED=1 make release
app=build/release/DerivedData/Build/Products/Release/Plainsong.app
codesign --verify --deep --strict "$app"
python3 -B Scripts/verify-pdf-renderer.py "$app/Contents/MacOS/PlainsongPDFRenderer"
probe=docs/evidence/2026-12-15-pdf-export-input/check-helper.py
python3 -B "$probe" "$app" --slow-render
python3 -B "$probe" "$app" --offline
python3 -B "$probe" "$app" --parent-exit
python3 -B "$probe" "$app" --profile
```

The [probe](../2026-12-15-pdf-export-input/check-helper.py) signs a temporary
sandboxed parent and verifies the copied renderer's digest. Only the temporary
preview bundle delays delivery. Revision 11 must return complete HTML and PDF
after 2.5 seconds without timing. A render of the wrong revision must fail
even with the right render ID. A 16-second delay must hit the unchanged
15-second deadline. Both refusals must have an empty body.

The hosted before/after experiment checks the complete route through the
parent and writer. For each arm, build the Plainsong scheme for testing and
copy its `Build/Products` tree to an empty location. Append the following
code to **only the copy** of
`Debug/Plainsong.app/Contents/Resources/preview/bundle.js`.

```js
;(() => {
    const forward = window.PlainsongBridge.receive.bind(window.PlainsongBridge);
    window.PlainsongBridge.receive = message => {
        if (message.name === "render") setTimeout(() => forward(message), 2500);
        else forward(message);
    };
})();
```

Save the copy's original entitlements, re-sign the outer test app, verify the
helper and Debug dylib hashes did not change, and run both tests. The older
host rejects both valid responses. The candidate must commit both files.

```sh
# products is the path of the copied Products directory.
host="$products/Debug/Plainsong.app"
codesign -d --entitlements - --xml "$host" > "$products/rights.plist"
shasum -a 256 "$host"/Contents/MacOS/{PlainsongPDFRenderer,Plainsong.debug.dylib} > "$products/inputs.sha256"
codesign --force --sign - --entitlements "$products/rights.plist" "$host"
codesign --verify --deep --strict "$host"
shasum -a 256 -c "$products/inputs.sha256"
xcodebuild -xctestrun "$products"/*.xctestrun -destination 'platform=macOS' -parallel-testing-enabled NO \
  -only-testing:PlainsongTests/ExportHTMLCommandAppTests/testExportWritesAStandaloneHTMLFileToANewDestination \
  -only-testing:PlainsongTests/ExportPDFWorkerAppTests/testNestedDocumentUsesItsOwnBaseDirectoryAndRejectsAnEscapingLink \
  test-without-building
```

## Real workspace grants and image containment

Use a fresh test directory in the home folder. The fixture generator uses
Python's standard library. The offline output check uses pypdfium2 and
Pillow in the analysis environment. Neither ships in the application.

```sh
proof=docs/evidence/2026-12-20-export-render-and-typing
root=$(mktemp -d "$HOME/Plainsong-396-XXXXXX")
python3 -B "$proof/powerbox.py" create "$root"
```

1. Start the sandboxed Release app. Use **Open…** to select the printed
   `ReviewFolder` directory. Grant just this directory. Open `Powerbox.md`.
2. Use **File → Export as HTML…** and **File → Export as PDF…**. Accept the
   proposed new file names in `ReviewFolder`. Each notice should mention one
   placeholder. Repeat both commands, selecting the parent of `ReviewFolder`
   as the destination in each save panel, without opening it as a workspace.
3. Open **File → Print…**. Check the page count and cancel the panel.
4. Validate both pairs of saved files.

```sh
python3 -B "$proof/powerbox.py" check "$root"
python3 -B "$proof/powerbox.py" check "$root" --destination "$root"
```

The recorded run used a copy with a separate bundle identifier and a new
outer ad hoc signature to avoid the owner's settings, recovery state and
previous grants. The arm64 host code section, host entitlements and complete
renderer matched the unsigned release build. The Open and Save panels were
real. These checks cover the local filesystem, without iCloud, Developer ID
or a print job.

For a path control, both Release builds also opened a workspace below
`/private/tmp`. Both products on both builds refused the default destination
with `linkOrNonRegularDestination`. The directory remained unchanged. The
panel notice groups several path checks and does not identify the exact
component. This control supplies no image evidence. The home-folder checks
above exercised both image transfer and file publication.

The HTML check compares the two embedded PNGs byte for byte. Allowed images
retain their inert relative source metadata. The escape must leave an
accessible text placeholder, with no blocked path or data. The PDF check
rasterizes the single page at twice its size and counts exact red, green
and blue pixels. Each 112 × 64 solid image should yield about 28,672
pixels. The escape must yield zero blue pixels and readable alt text.

## E9 paired rounds

Run both products and both scenarios on the same machine. The first
command checks functional outcomes with two rounds. The second requires
16 paired rounds per report with the default settings and admits a run
only after the one-minute load falls to 6 or below with no build active.

```sh
unset PLAINSONG_E9_TYPING_ROUNDS PLAINSONG_MAX_LOAD
Scripts/run-export-html-e9.sh --smoke --typing Release
Scripts/run-export-html-e9.sh --typing Release
```

Use a separate clean checkout of the reviewed head to reproduce the
baseline. Apply only the five Swift files and the two scripts below to
that checkout. The app, packages, project inputs and fixtures must match
`489175a4`. Use separate build directories and serialize the runs.

```sh
base=489175a492a57ec47fc6bf2f332014f70378c96f
tmp=$(mktemp -d)
git clone -q --local --no-checkout . "$tmp/source"
git -C "$tmp/source" checkout -q --detach "$base"
for f in PerformanceTests/AppBackedEditorPerformanceTests+ExportTyping{Bursts,Isolation}.swift \
         PerformanceTests/ExportTypingIsolation{Statistics,Summary,SummaryTests}.swift \
         Scripts/{run-export-html-e9.sh,verify-export-typing.py}
do
    cp -p "$f" "$tmp/source/$f"
    cmp "$f" "$tmp/source/$f"
done
git -C "$tmp/source" diff --exit-code HEAD -- App Packages project.yml Package.resolved Fixtures
(cd "$tmp/source" && PLAINSONG_E9_BUILD_ROOT="$tmp/baseline" Scripts/run-export-html-e9.sh --typing Release)
```

The [runner check](../../../Scripts/verify-export-typing.py) refuses a
skipped test, missing or duplicate reports, incomplete rounds, mismatched
schedules, truncated tails, unexpected writes and unsuccessful Release
gates. It applies to the original stdout log. The archived samples contain
just the four complete `E9 TYPING JSON` lines from that stream. Each JSON
receipt contains the raw record hash and the original stdout and stderr
hashes. An entry load limit cannot guarantee a constant load during a run.
The round minima and maxima are in the receipts.

```sh
proof=docs/evidence/2026-12-20-export-render-and-typing
python3 -B "$proof/audit-typing.py" "$proof"/e9-*.log.gz
```

This independent check uses only the Python standard library. It reconstructs
the default 16 pairs, per-round deadlines, phase offsets, interleaving, three
post-export keys, observed outcomes and active coverage. It recalculates
nearest-rank percentiles, budget shares and all 10,000 whole-round bootstrap
draws from seed 20261118. Its exit status checks whether the stored data and
verdict agree. A reproduced negative verdict remains a failed performance gate even
if the audit itself succeeds.

## Matched startup and sustained deadlines

The [pinned comparison](../2026-12-15-pdf-export-input/README.md) uses a
different workload and admits each launch at one-minute load up to 14,
as in the [prior review](../../perf/2026-12-19-export-review.md).
Use the same package pins and a clean source checkout with the patch
applied to the reviewed head and recorded in the revision being compared.
The recorded run used a temporary commit in a disposable local clone.
Its tree contains the same production sources. The manifest records the
local object ID and source fingerprints. The retained 38 test hashes
must match the previous pinned comparison. The new E9 files never enter
either build in this replay.

```sh
compare=docs/evidence/2026-12-15-pdf-export-input/compare.py
main=5afbfd3fa1935ebd63a22a617bf5db7a65d969a7
python3 -B "$compare" --compare HEAD --integrate-main "$main" --max-load 14
python3 -B "$compare" --compare HEAD --integrate-main "$main" --max-load 14 --full-pdf
```

Each archive preserves the eight launch groups. The only redaction replaces
the local scratch directory in the manifest's build paths and eight host
records. Raw build and launch hashes refer to the original logs. The
following checks must reproduce the two tables exactly.

```sh
proof=docs/evidence/2026-12-20-export-render-and-typing
compare=docs/evidence/2026-12-15-pdf-export-input/compare.py
for arm in "$proof"/integrated-*; do
    python3 -B "$compare" --summarize "$arm/samples.txt.gz" | cmp - "$arm/summary.tsv"
    python3 -B "$compare" --matched "$arm/samples.txt.gz" | cmp - "$arm/matched.tsv"
done
```

Both the full run and the second short run initially failed the 120-second
admission check before launch 1. Each build had already succeeded. I
preserved the two signed Release product directories, test run files,
and source tree using copy-on-write copies. I checked the files before
the temporary build paths were removed. The [admission record](admissions.json)
keeps the initial attempts separate from the measured launches.

After the system cooled, I restored the same files at the same paths with
fresh test DerivedData. I rechecked the macOS and Xcode versions, pinned
inputs, build logs, signatures and digests. The existing `measure` function
then started at launch 1, under the same shared lock, with its original
eight-launch order and load ceiling. The manifests include this step under
`prelaunchResume`. A clean rerun can use the public commands above without
preserving any build outputs if the machine is ready after compilation.

## HTML validation at the transfer limit

Compile the actual output validator together with the small measurement
driver. Use macOS 26 or newer and Swift 6.2 or newer to exercise both the
span and fallback implementations. The scalar path is forced separately
on the same machine. This isolates validation after allocating the input
and excludes the rest of the export pipeline.

```sh
proof=docs/evidence/2026-12-20-export-render-and-typing
tmp=$(mktemp -d)
( echo 'import Foundation'
  sed -n '/^enum ExportRendererOutput:/,/^}/p' App/ExportPDFTransport.swift
) > "$tmp/Renderer.swift"
cp "$proof/validate-html.swift" "$tmp/main.swift"
xcrun swiftc -O -swift-version 6 -target arm64-apple-macos14 "$tmp/Renderer.swift" "$tmp/main.swift" -o "$tmp/check"
for mode in check previous current fallback fallback current previous; do
    "$tmp/check" "$mode"
done
```

Each mode runs in a fresh process. A four-byte scalar crosses each
internal 64 KiB boundary of the valid 64 MiB input. A final mutation
replaces the last payload byte with 0xFF and must fail. The peak value
is the change in `ru_maxrss` across five successful validations. A zero
change means the process did not exceed its prior high-water mark.

## Translated renderer on Apple silicon

This check requires an installed x86_64 translation runtime. The sandboxed
probe parent stays arm64. Extract the renderer from the original universal
release into a separate copy. Verify the translated slice again after
the test. Use the same `app` and `probe` as in the late-completion check.

```sh
tmp=$(mktemp -d)
copy="$tmp/Plainsong.app"
child=Contents/MacOS/PlainsongPDFRenderer
arch -x86_64 /usr/bin/uname -m
cp -cR "$app" "$copy"
lipo -thin x86_64 "$app/$child" -output "$tmp/reference"
lipo -thin x86_64 "$app/$child" -output "$copy/$child"
codesign --verify --strict "$copy/$child"
codesign -d --entitlements - --xml "$app" > "$tmp/host.plist"
codesign --force --sign - --entitlements "$tmp/host.plist" "$copy"
codesign --verify --deep --strict "$copy"
cmp "$tmp/reference" "$copy/$child"
python3 -B "$probe" "$copy" --slow-render
python3 -B "$probe" "$copy" --profile
cmp "$tmp/reference" "$copy/$child"
```

The [receipt](translated.json) lists the original x86_64 UUID, profile
data, refusal reasons and per-process sizes. It covers the child process,
with no claim about a translated editor, native Intel execution or older
WebKit versions.

## Diagram-heavy Markdown without an artificial delay

[diagrams.py](diagrams.py) creates the exact Markdown used in the helper
and [File menu comparison](desktop.json). It uses the standard library to
write new files exclusively. The optional PDF check uses pypdfium2, the
same tool as the Powerbox check.

```sh
workload=docs/evidence/2026-12-20-export-render-and-typing/diagrams.py
tmp=$(mktemp -d "$HOME/Plainsong-diagrams.XXXXXX")
for n in 40 80 160
do
  python3 -B "$workload" create "$tmp" --count "$n"
done
```

For the File menu comparison use separate empty directories for each
sandboxed Release build. Open `Mermaid-160.md` and save HTML, then PDF
to the same directory without editing the source. Keep the default base
name. Record both notices and any files that appear. Where both succeed,
check every SVG and every row of PDF text. The checks require exactly one
of each numbered Input, Render and Result label per diagram in order.
Text bounds must remain on the same page and clear of adjacent text rows.
Font and PDF metadata differences can change a file digest across runs.

```sh
python3 -B "$workload" check "$tmp" --count 160
```

To repeat the manual Print observation, relaunch each app and open the
same file. Request Print twice in that session. Cancel any system panel
that opens and record the visible page count. Do not submit a job. The
notice cannot identify which of two 15-second waits expired. The app
uses the same failure detail for the initial render and the HTML barrier.

### Check the captured page geometry with a second PDF engine

The optional [raster check](desktop-paint.py) is specific to the recorded
dark-theme File menu PDF. It checks the document digest and uses
`pdftoppm` and Pillow. From the root of the unpacked local review kit,
run the following command. The pixel digests refer to Poppler 26.11.0
at 72 dpi on this machine. Rendering engines can differ in antialiasing.

```sh
proof=docs/evidence/2026-12-20-export-render-and-typing
python3 -B "$proof/desktop-paint.py" examples/Desktop/Mermaid-160.pdf
```

Compare the two records with [desktop-paint.json](desktop-paint.json).
For each dark page, group horizontal lines with more than 450 light
pixels. Pair the three top spans with the three bottom spans in each
row. Require a continuous light line across each of the two gaps between
nodes, ignoring two pixels by each vertical edge. Count the box edges,
connections, inter-row gaps and clearance from the page boundary. This
is a geometric check of the fixed fixture. It does not interpret Mermaid
syntax or detect every possible visual defect. Review the first, last
and adjacent rows across the break at original size.

For a second check on workspace permissions, I rendered both Powerbox
PDFs with Poppler at 108 dpi. Both 1,200 × 669 RGB images had digest
`ba8512b4dcfada1c9dee4586a548887a5e99781e84bbef50806f442563e52f7d`.
The last placeholder's dashed outline reaches the bottom edge. Its
alt text and both allowed images remained visible.

### Helper comparison

Total time alone cannot tell whether the two-second watchdog ran.

The recorded comparison uses the actual framed renderer reply, before
the parent checks the version. Use the same request construction and
framing as in the [probe](../2026-12-15-pdf-export-input/check-helper.py),
with version 11, standard line breaks, empty assets and light Markdown.
Save the body after the response header and metadata. Record the revision
and the optional timing separately. To examine the older helper, read
the optional fields even when its `ready` reply has no version. Keep
production validation unchanged.

The exploratory sequence started with 40 diagrams and doubled until a
successful candidate HTML response had no timing. Both products on both
builds then used the 80-diagram source. The follow-up fixed the count at
160 before starting and reversed the order of the two builds for each
format. Verify the source digest, zero omissions, the exact number of
SVGs and sequential labels in the PDF. A timing value can be present on
one run and absent on another, depending on completion time.

### Locate a repeated Print timeout

For the [diagnostic runs](print-trace.json), use a disposable Debug
checkout of each build. Add monotonic uptime observations immediately
before and after `renderForExport`, `exportHTML(matchingRenderID:)` and
`captureExportPDF(pageAspect:)` in `renderStaticExportHTML` and
`runExportPrint`. Keep all deadlines and callbacks intact. Generate the
same 160-diagram string in the hosted `ExportHTMLCommandAppTests`
fixture, naming the file `Mermaid-160.md`. Record the document page count
through `printDocumentObserver` and the outcome through
`didFinishOperation`. Set `printOperationRunner` to return false. This
keeps the print job inside the test.

Await `printCurrentDocument()` three times on that AppState, sleeping
three seconds between operations. Require either a complete document
and cancellation or a render timeout with no document. Log each outcome
and check that the export directory stays empty. Only the added log
statements and test differ from the three product versions. Each run used
a fresh host process under the shared Xcode lock. The recorded event
times are relative to the first call. A successful diagnostic test can
contain a timeout. Read the per-request results.

### Identify waits in a separate Release renderer

The [stage trace](renderer-phases.json) uses the candidate renderer with
monotonic timestamps immediately before and after `renderForExport`,
`exportHTML(matchingRenderID:)` and `captureExportPDF`. The temporary
scheme builds only the renderer. Both the renderer patch and the
sandboxed test driver have digests in the receipt. The optional
reproduction files are in `diagnostics/Renderer` in the local review
archive. The regular app and helper contain none of this logging.

Use the same arm64 Release settings as the paint comparison below. Leave
the preview files, network policy and all deadlines unchanged. Use the
same sandboxed parent with version 11 and the original diagram sources.
After building, start the series under the shared lock with the one-minute
load at or below 14. This series locates the stage of each refusal. Its
order is fixed and it does not estimate a failure rate.

Launch a new parent and child for every row. Start with 80 diagrams and
light HTML. Then run light HTML, dark HTML, dark PDF and light PDF with
160 diagrams, followed by the same four requests in reverse. Finish with
80 diagrams and light PDF. Check the version, omissions, length and SVG
or PDF label counts on success. A timeout must have no body. Require
the unfinished stage to have waited at least 15 seconds. Record all
timestamps relative to entry into the renderer. The total duration is
measured separately in the test driver.

## Separating process isolation from offscreen painting

The feature test for `ExportPDFPieceCapture.needsPaintReply` is the
only production source change between these two arms. I checked the
renderer, PreviewKit and MarkdownCore sources against the candidate.
Both variants keep the isolated helper and use the identical unmodified
preview bundle. Use a disposable copy of the project with a temporary
scheme under `schemes` in `project.yml`.

```yaml
  PaintProbe:
    build:
      targets:
        PlainsongPDFRenderer: all
```

Build once with the shipping predicate and again with only
`macOSMajorVersion == 27 && !hasWindow` replaced by `false` in
`Packages/PreviewKit/Sources/PreviewKit/ExportPDFWebView.swift`.
Use identical settings and retain the two outputs separately.

```sh
make generate
xcodebuild -project Plainsong.xcodeproj -scheme PaintProbe -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" -jobs 2 \
  -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates MARKETING_VERSION=0.1.0 \
  CURRENT_PROJECT_VERSION=337 PLAINSONG_UPDATES_ENABLED=YES CODE_SIGN_STYLE=Automatic \
  CODE_SIGN_IDENTITY=- PLAINSONG_STRIP_SHIPPED_BINARY=YES ONLY_ACTIVE_ARCH=YES \
  COMPILER_INDEX_STORE_ENABLE=NO build
python3 -B Scripts/verify-pdf-renderer.py "$derived/Build/Products/Release/PlainsongPDFRenderer"
```

Stage the original sandboxed [test parent](../2026-12-15-pdf-export-input/ProbeHost.swift)
and each signed child using the setup in
[check-helper.py](../2026-12-15-pdf-export-input/check-helper.py). Compare
the child digest before and after staging. For each arm run short then
full PDF with `--container --profile` in a fresh process per request.
Use the version 11 light-theme Markdown request from `capture`, the first
132,076 bytes of `Fixtures/large-1mb.md` and all 1,048,962 bytes.
Omit assets. Start the monotonic clock just before launching the test
parent, stop it after collecting its stdout and exit code, and retain
the PDF body after the length-prefixed property list.

A enables the reply and B disables it. Run ABBA and then BAAB with the same
binaries. Check the revision, size, EOF and 160 or 1,274 omissions.
Use pypdfium2 to extract every page's text and match standalone
`Section NNNNN` headings in order. Print the full list of page sizes
and render each page with scale 1 (72 dpi). The raster digest per file
concatenates each page's big-endian UInt32 width, big-endian UInt32
height and RGB bytes in page order. Compare every page against the
first file of that size within the series. The PDF container can vary
even when page contents match.

The measured interval includes process and WebKit launch, render,
finalization, capture and transfer. These runs do not exercise a Save
panel, app publication or physical input. They can isolate the effect of
enabling the reply in the renderer on this system. They cannot explain
the underlying WebKit mechanism or predict other macOS releases.

### Repeat and inspect the matching deadlines

Before computing the last two series I planned one more short and one
more full series. The first two short comparisons differed on sustained
start-to-update p95. The first full comparison also had a 57.9 s main
export. Keep the full initial series in both cases. Start each additional
series only with a one-minute entry load at or below 6. Continue to use
the identical ceiling of 14 for each individual launch.

Short 3 reuses the Short 2 binaries. Full 2 reuses Full 1. Between runs
keep the two signed product trees and the test sources at their original
paths. Verify the test files, app and renderer hashes, build log hashes,
modes, links and signatures. Start with fresh test DerivedData and an
empty launch list. Use the same `measure` function and new output paths.
The two extra manifests identify the prior builds under `prebuiltReplay`.
A rebuild can use the same public comparison command with the same
sources and fixture. It may have different binary hashes.

The [matched summary](paired-input.tsv) groups all complete runs by PDF
size. It uses the same input cutoff as `--matched` after dropping the
first Return and Backspace. A group's HTML rows refer to the type of
PDF that preceded the HTML export. HTML itself always uses the full
fixture. The table shows both actions together and separately. The
split by Return and Backspace was added during analysis of the short
repeats. Read it as an exploratory check. The [calculation](paired-input.py) checks the record digests,
launch order, source and workload fingerprints and scheduled key actions.

```sh
proof=docs/evidence/2026-12-20-export-render-and-typing
python3 -B "$proof/paired-input.py" "$proof"/integrated-* | cmp - "$proof/paired-input.tsv"
```

The wait is the delay from the scheduled key to the start of handling.
`handler` measures time spent in the edit handler. `display` includes
the handler and hosted view update. `total` also includes the wait.
`handlerCPU` and `cpu` measure main-thread CPU time in the handler and
across the complete update respectively. All six measures use milliseconds.
The paired delta subtracts main from the integration at each common
deadline and reports the median of those differences. The last two columns
compare the separate medians within each launch pair. Do not count all
keystrokes as independent launches.

The [finish intervals](finish.tsv) use the same cold records before
selecting matching deadlines. For each process, keep the four exports
in their original order. Subtract the time at `didPrepareArtifact` from
the `didFinishOperation` callback. The interval includes the final
revision check, synchronous writer, cleanup and presentation of the
result. In main it can also include HTML encoding and controller teardown.
This measure cannot identify the duration of one specific call.

Count an input only if it was scheduled on or after the start of that
interval and strictly before its end. Count a late input when time from
its scheduled deadline through the hosted update reaches 16 ms.
The no-edit slots have no scheduled inputs. These are observations of
the workload's timing, without forcing particular keys into the interval.

```sh
proof=docs/evidence/2026-12-20-export-render-and-typing
python3 -B "$proof/paired-input.py" --finish "$proof"/integrated-* | cmp - "$proof/finish.tsv"
```

## Time the first synchronous write separately

Use two disposable copies of the fixed #396 source. Start each from
the same uninstrumented product and test sources. The [stage trace](publication.json)
and [two-arm follow-up](ubiquity.json) include the diagnostic patch and
binary digests, process order, entry loads, raw event offsets, derived
intervals and summary values. The optional patches in the separate local
review archive apply independently. They are outside both production
patches. No measurement in this section contributes a key to E9.

Use arm64 Release with testability. Under the shared Xcode lock start a
fresh host for each launch. Require a one-minute load of at most 12 to
enter each series and at most 14 per launch. Use the same prefix of
`Fixtures/large-1mb.md` through section 160 for both products. Create
four unique destinations in a local temporary workspace. Verify the result
URL, product signature, 160 omissions and a released controller after
each export. P means PDF and H means HTML.

1. Alternate PHHP, HPPH, HPPH, PHHP. Record monotonic nanosecond
   timestamps at `didPrepareArtifact`, writer entry, private-root
   resolution, the beginning of preflight, inventory entry and return,
   preflight completion, directory acquisition, the Foundation request,
   literal path resolution, directory checks, validation, staged write,
   publication, cleanup, writer return and task completion. Use
   `offsetIndices` in the receipt for the exact half-open interval
   boundaries. Inventory and the two inner directory intervals overlap
   their parent intervals.
2. In a fresh copy, keep those observations and also time the two
   `ubiquitous` calls inside publication. Record each result and whether
   it ran on the main thread. Before all four exports, await a detached
   task that obtains the temporary directory. In the treatment only,
   call `isUbiquitousItem(at:)` on that directory. Queue PHHP, PHHP,
   HPPH, HPPH twice. Use the treatment on launches 2, 3, 5 and 8.
   Require two main-thread destination checks per write. Do not pass a
   decision from the detached task to the writer.

Compare first writes per process and report later writes separately.
Every recorded interval uses the same monotonic clock. The writer
includes the synchronous destination checks and scope handling. The
outermost interval ends when the test resumes after the task. It excludes
rendering, capture and transfer. Instrumentation adds overhead.

## Regression and tooling commands

Use a separate DerivedData directory for each checkout. Serialize all
Xcode builds, simulator probes and performance runs with the repository
lock. The public E9 command and the pinned comparison acquire the lock
themselves. The iOS tooling suite tests lock behavior and must start
without an outer lock.

```sh
lock=/private/tmp/plainsong-xcodebuild-test.lock
lockf -k -t 10800 "$lock" env TEST_RUNNER_PLAINSONG_PDF_ACCEPTANCE_1MB=1 \
  make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1
make test-ci-tooling
make test-ios-tooling
python3 -B docs/evidence/2026-12-15-pdf-export-input/selftest.py
python3 -B -m unittest discover -s Scripts/ci/tests -p test_pdf_renderer_signature.py
```

The [test receipt](tests.json) separates the normal suite, focused checks,
the Release summary tests, simulator coverage and the integrated check.
For the integration run, apply the changes to main at
`5afbfd3fa1935ebd63a22a617bf5db7a65d969a7` and verify the production
fingerprint. Run all of PreviewKit and the listed 23 Mac suites. The
acceptance case is opt-in even with a suite filter.

```sh
proof=docs/evidence/2026-12-20-export-render-and-typing
targets=$(python3 -c 'import json,sys
suites = json.load(open(sys.argv[1]))["mainIntegration"]["appSuites"]
print(" ".join("PlainsongTests/" + name for name in suites))' "$proof/tests.json")
lockf -k -t 10800 "$lock" python3 -B Scripts/ci/package-workspace.py build PreviewKit
lockf -k -t 10800 "$lock" python3 -B Scripts/ci/package-workspace.py test PreviewKit
lockf -k -t 10800 "$lock" env TEST_RUNNER_PLAINSONG_PDF_ACCEPTANCE_1MB=1 \
  XCODE_TEST_TARGETS="$targets" make test-hosted
```

The additional WorkspaceKit check uses a temporary APFS image. Run it on
the original patched checkout after building the WorkspaceKit tests.
Its separate result does not alter the original suite's skip count.

```sh
lockf -k -t 10800 "$lock" env PLAINSONG_RUN_EXPORT_DISK_IMAGE_PROBE=1 \
  TEST_RUNNER_PLAINSONG_RUN_EXPORT_DISK_IMAGE_PROBE=1 \
  python3 -B Scripts/ci/package-workspace.py test WorkspaceKit \
  ExportArtifactWriterTests/testRealDiskImageRootIsRefusedAndItsSubfolderCommits
```

The iOS 27 checks used a dedicated iPhone 17 Pro simulator, serial
Debug testing and the repository package pins. Use the simulator's
UDID in place of `device` and regenerate the project first.

```sh
run_export_simulator_tests() {
  scheme=$1
  shift
  lockf -k -t 10800 "$lock" xcodebuild -project Plainsong.xcodeproj \
    -scheme "$scheme" -sdk iphonesimulator -destination "platform=iOS Simulator,id=$device" \
    -configuration Debug -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates \
    -parallel-testing-enabled NO -jobs 2 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
    ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf "$@" test
}
run_export_simulator_tests PlainsongIOS \
  -only-testing:PlainsongIOSTests/IOSDocumentExportGrantTests \
  -only-testing:PlainsongIOSTests/IOSExportFileNameTests \
  -only-testing:PlainsongIOSTests/IOSDocumentExportSmokeTests \
  -only-testing:PlainsongIOSTests/IOSExportThemeTests
run_export_simulator_tests IOSPreview \
  -only-testing:IOSPreviewTests/ExportProviderAuthorityTests \
  -only-testing:IOSPreviewTests/ExportRenderLifecycleTests \
  -only-testing:IOSPreviewTests/ExportLeasedResourceResolverTests \
  -only-testing:IOSPreviewTests/ExportHTMLOmissionCountTests \
  -only-testing:IOSPreviewTests/ExportNetworkInterceptorTests \
  -only-testing:IOSPreviewTests/ExportPDFPieceCaptureTests \
  -only-testing:IOSPreviewTests/PreviewInitialReadinessTests
```

All three opt-in print-sheet tests skipped due to the absence of a
configured CUPS destination. Their actual execution can submit real
jobs. The manual check in this report stops at the Print panel.
