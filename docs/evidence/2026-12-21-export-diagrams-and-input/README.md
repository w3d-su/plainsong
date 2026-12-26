# Evidence for diagram rendering, first file publication and typing

See the [Release report](../../perf/2026-12-21-export-diagrams-and-input.md) for results, limitations and build identities and the [decision](../../decisions/2026-12-21-export-diagrams-and-input.md) for the design.

## What is missing

Archiving stopped partway through the third comparison. As of December 23, 2026:

- `comparison3/` and `typing/release3-*` are not in the repository. The instructions and links below that name them cannot be followed yet.
- The launch records of the report's experiments on the render location, the first destination lookup, the lifetime of the renderer's page and a 260 ms exit delay are not in the repository. Neither are `completion-first`, `early`, `draw` and `core-pairs.py`, which the report places in the diagnostic archive. `diagnostics/lifetime.json.gz` holds a different experiment with 16 launches.
- The two saved E9 receipts in `typing/` predate the check of positions 1–3 after a cancellation. The [December 22 evidence](../2026-12-22-export-typing-host-role/) has two Release receipts of the current workload.
- `check.py` therefore stops at `Changed workload` in its `typing` step. The tables before that step, `publication` and `runtime` still replay.

## Audit the saved measurements

Run from the repository root, with Python 3.11 or later, Git and the original comparison commits available. Use Python with assertions enabled. No app launch is needed to replay the numbers.

```sh
e=docs/evidence/2026-12-21-export-diagrams-and-input
python3 -B "$e/check.py"
```

The replay checks recorded output and recomputes the tables. It does not re-render or sign any files. The original products and the test logs contain local machine paths and are kept outside the repository. The archive includes timing data, fixture and binary identities and numeric records. The comparison uses the same scheduled deadlines as [the previous comparison](../2026-12-20-export-render-and-typing/). First-pair, active, sustained matched and idle measurements have different denominators.

| Question | Instructions and data |
| --- | --- |
| Does immediate insertion slow down later geometry reads? Does a pending bridge call change the outcome? | [Crossed experiment, diagnostic patches and measurements](probe/) |
| Do initialization and shutdown choices affect the host's cursor call? | [Diagnostic builds, offsets, windows and activation](diagnostics/) |
| How do the unchanged Release workloads compare to main? | [Initial run and pilot](comparison/), [second integration](comparison2/) and [third comparison](comparison3/), with 88 launches per comparison |
| Are both same-document and second-document E9 results covered? | [Typing receipts](typing/), [original checks](../2026-12-20-export-render-and-typing/audit-typing.py) and [added cancellation checks](audit-typing.py) |
| Does the first publication behave differently if HTML comes first? | [Interleaved publication timestamps](runtime/publication.json) |
| Does an active editor window affect short PDF results? | [Window observations and source identities](foreground/) |
| Can large image sets cross the transfer limit from duplicate requests? | [Request-level check](asset-count.py) and [original observations](runtime/release2-images.json) |

## Release renderer and page verification

Build the ad hoc universal Release product from a disposable candidate checkout. Follow the project's shared Xcode test lock. These instructions assume a Mac with Xcode and the pinned packages, Python with Pillow and pypdfium2, and Poppler's `pdftoppm` command. Use new output directories for every run.

```sh
e=docs/evidence/2026-12-21-export-diagrams-and-input
control=docs/evidence/2026-12-15-pdf-export-input/check-helper.py
PLAINSONG_UNSIGNED=1 make release
app=build/release/DerivedData/Build/Products/Release/Plainsong.app
codesign --verify --deep --strict "$app"
python3 -B Scripts/verify-pdf-renderer.py "$app/Contents/MacOS/PlainsongPDFRenderer"
python3 -B "$control" "$app" --parent-exit
python3 -B "$control" "$app" --offline
python3 -B "$control" "$app" --slow-render
python3 -B "$control" "$app"
python3 -B "$control" "$app" --profile
python3 -B "$e/activation.py" "$app"
scratch=$(mktemp -d)
python3 -B "$e/diagrams.py" "$app" "$scratch/diagrams" \
  160:html:light 160:pdf:light 160:pdf:dark 160:html:dark \
  320:html:dark 320:pdf:dark 400:pdf:light 400:html:light \
  160:pdf:light 160:html:light 160:html:dark 160:pdf:dark
python3 -B "$e/paint.py" "$scratch/diagrams"
python3 -B "$e/mixed.py" "$app" "$scratch/mixed"
```

The test parent runs in a sandbox and uses the original signed child from the build and its bundled resources. The ordinary runs verify the revision, zero omissions, exact numbered Input, Render and Result labels, script and URL restrictions in HTML, and page text in PDF. The raster check counts node boxes, links and gaps. The observer samples running application activation policy independently. A process can be unregistered at startup. Count unavailable observations separately. A delayed test page exercises the 2.5-second completion, wrong version and timeout controls.

Read the ordered case arrays in the [integrated](runtime/integrated/diagrams.json) and [universal](runtime/universal/diagrams.json) reports to repeat each sequence. For the translated check, use the [previous isolated Rosetta procedure](../2026-12-20-export-render-and-typing/) with the new universal app. Run the delay and profile controls, then HTML and PDF for 160 light diagrams. The [translated evidence](runtime/universal/translated.json) concerns the x86_64 slice running on Apple silicon.

The [duplicate-block check](runtime/integrated/mixed.json) uses 64 identical valid charts, one invalid block and 64 more duplicates. It verifies root ID uniqueness, absence of pending wrappers, exact error position and error text in both Markdown and MDX exports. Each file is rendered in a new child. The archived check used the integrated arm64 build.

## Publication

The [instrumentation](runtime/publication.patch.gz) is only for a disposable source copy. Apply it to the PR branch with the fixes. Build PerformanceTests in Release with testability enabled. Use a new host for each line of the `order` array in the receipt. Set `TEST_RUNNER_P396_ORDER` to that line's four-letter value and run `PerformanceTests/AppBackedEditorPerformanceTests/testPublicationPhases396` with `test-without-building`. Each P denotes one PDF and each H denotes HTML. The 132,076-byte source should yield 160 omissions per file. Relative timestamps use nanoseconds. The interval boundaries have the same indices as [the previous record](../2026-12-20-export-render-and-typing/publication.json). The final synchronous write still checks its own destination. These local measurements do not exercise iCloud delays or other volumes.

## Correctness and E9

```sh
TEST_RUNNER_PLAINSONG_EXPORT_IMAGE_BUDGET=1 \
TEST_RUNNER_PLAINSONG_EXPORT_MERMAID_160=1 \
TEST_RUNNER_PLAINSONG_PDF_ACCEPTANCE_1MB=1 \
  make -k test SHARED_PACKAGE_BUILD=1 TEST_PACKAGES_JOBS=1
Scripts/run-export-html-e9.sh --typing Release
python3 -B "$e/retrospective.py" | diff - "$e/retrospective.tsv"
```

The first command includes the repeated Print preparation with the same 160 numbered flowcharts. The second uses the public runner with its own lock, default admission load and 16 paired rounds. Repeat it on the local PR snapshot and the clean integration with the measured main. Use the exact source for both the product and its tests. The [prior procedure](../2026-12-20-export-render-and-typing/) describes the separate cancellation and continued-editing workloads. These hosted samples do not measure a physical keyboard or the display refresh.

## System file panels and Print

Use a new empty local directory in the user's home folder. Create the Powerbox fixture with [powerbox.py](../2026-12-20-export-render-and-typing/powerbox.py) and the 160 and 320 fixtures with [diagrams.py](../2026-12-20-export-render-and-typing/diagrams.py) in its ReviewFolder. Keep the outside file and escaping link intact. Use a sandboxed Release app with clean grants. To keep the test separate from an existing installation, change only the outer identifier on a disposable copy, re-sign the outer bundle with the same entitlements and compare the app text and embedded renderer to the packaged product.

Open ReviewFolder in the app. Export both diagram documents through the File menu to their default names. Open Print twice for the 160-diagram document and record the page count before cancelling. Reopen the folder and select Powerbox.md from the sidebar. Save each format inside the workspace, then outside to its parent via the Save panel. Do not grant the parent as a workspace. Use both destination variants in the [original procedure](../2026-12-20-export-render-and-typing/). Check the numbered rows and render each page with [paint.py](paint.py). The [observed outputs](runtime/desktop.json) include digests. Compare page content, since PDF metadata may vary by run.

## Checking the foreground comparison

Run `python3 -B "$e/foreground/focus-report.py"` and compare standard output with [the saved table](foreground/totals.tsv). The compressed events contain no document content. The exact Swift entry point and counter source are in [the diagnostic source](foreground/InputWindowProbe396.swift.gz). The application has a unique identifier per arm and terminates after one export. The source comparison uses the [two recorded trees](foreground/sources.json) under App, Packages, project.yml and Package.resolved excluding tests and Markdown documentation. It undoes the test-only removal of the app entry annotation and change of bundle identifier before matching each tracked blob.

Use the 132,076-byte prefix of Fixtures/large-1mb.md before section 00161 as an application resource named `Probe396.txt`. Build with testability in Release on arm64. Launch the separate probes with `--run-fixture396` in the order in [order.txt](foreground/order.txt). For foreground entries use a normal new launch and the additional argument `--warm-window`. For background entries ask Launch Services to launch without activation. Confirm observed activation, key window, visibility and first responder independently. The Swift probe creates temporary sessions and invokes their editor APIs directly. Measurements include the scheduled wait and end at the display request. They exclude physical input and panel refresh.

## Optional render diagnostics

Run `python3 -B "$e/timing-coverage.py"` to reproduce [sample coverage and total duration](timing-coverage.tsv). The four export traces per cold host include the two with typing and the two without. The older pinned harness requires a measured render interval to write a complete trace. The coverage number there only describes complete formal runs. If a trace were missing, that invocation would fail separately. The diagram runner instead accepts a verified completion with no optional measurement and counts it as missing timing. Its durations start before launching the sandbox parent. The independent delay and error controls are in the renderer checks, outside these tables. See the total duration columns when comparing large documents.

## Repeat the third comparison

The fixed [schedule](schedule.py) pairs consecutive launches in the original order. Run it on each comparison directory. Each arm contains 32 short-PDF processes and 12 full-PDF processes. Every short pair must supply the first 32 positions. Indices 2 through 31 count toward the fixed sustained comparison, including every deadline after completion. The columns starting with `pSign` and `pDiscordant` are two-sided sign tests on paired differences and disagreements in the count at or above 16 ms. The suffix 30 applies a Bonferroni correction for the 30 sustained positions. These diagnostics do not set an alternative passing threshold.

```sh
e=docs/evidence/2026-12-21-export-diagrams-and-input
for name in comparison comparison2 comparison3
do
    python3 -B "$e/schedule.py" "$e/$name" | diff - "$e/$name/schedule.tsv"
done
python3 -B "$e/audit-typing.py" "$e"/typing/release3-*.log.gz
```

Use one disposable checkout per E9 build. For the main control, overlay only the seven test and script files listed under `workloadFilesSHA256` in the control receipt. Verify the App, AppIOS, Packages, project.yml, Package.resolved, preview source and fixture trees are identical to main before running. Run the PR and the integrated sources with their own tests. Confirm all seven file digests match across the three builds. Keep the original commands, admission check and 16 paired rounds. Save both the exit status and all four reports on failure. The original two records in `typing/` predate the additional same-document checks. Use the earlier [audit](../2026-12-20-export-render-and-typing/audit-typing.py) for those two. The new [audit](audit-typing.py) repeats those calculations and additionally replays the comparisons for positions 1–3 after cancellation.

The independent image test uses an instrumented parent connected to each real renderer. It supplies distinct PNGs and checks every request, byte, embedded image and placeholder. Repeat on both integrated and universal App bundles with an unused output path for each. The full hosted suite separately exercises the real Swift parent.

```sh
python3 -B "$e/asset-count.py" "$app" "$scratch/asset-count.json"
```

Repeat the desktop procedure with a new isolated app identifier, grant and folder. Open the 160-diagram Print panel three times. Record each panel's page count and cancel each one. Compare the renderer, preview page, signed rights and the arm64 code section to the original packaged product. No test requires sending a physical print job.

## Detect a regression after publication

Run `python3 -B "$e/completion.py" "$e/comparison3" --check` to recompute [the third short PDF comparison](comparison3/completion.tsv) from raw launches. An exit of 1 reports observed increases or incomplete pairs. A malformed or truncated series is an error. Omit `--check` to reproduce the table regardless of direction. The evidence integrity check uses this reporting mode. It can succeed for a faithfully recorded regression.

`fixed30` includes all 960 sustained inputs per arm. `bothFinished` compares identical deadlines on or after both completions. `shared600` also requires the deadline to fall before both completions plus 600 ms. `own600` uses each launch's own interval and therefore has no summed time decomposition. The checker verifies that the first 32 deadlines cover both windows. The columns for time changes are sums of differences in milliseconds across the same scheduled positions. They separate delay before starting, handler CPU, later main-thread CPU through display and the remaining wall time. The last term includes scheduling, waiting and measurement overhead.

The optional check reports any measured increase in the pooled median, p95, number or share reaching 16 ms or the median of the differences between paired launch medians. It compares unrounded observations. The flags summarize directions for investigation, without declaring a cause, equivalence, physical latency or E9 acceptance. Read them with all individual deadlines, idle and active samples, and the actual E9 reports. The physical gate remains separate.

## Compare complete export times

The [elapsed-time script](elapsed.py) checks the digest of every launch group, task order, number of returned bytes, image omissions and paired order, then reads the finish times. Run `python3 -B "$e/elapsed.py" "$e/comparison3" | diff - "$e/comparison3/elapsed.tsv"`. Every group includes typed PDF, untyped PDF, typed HTML and untyped HTML, in that order. Both HTML documents always have the full size. `medianDifferenceMs` subtracts the two medians. `medianPairedChangeMs` takes the median of adjacent paired changes. A positive change means the integration took longer.
