# Editing, frontmatter and file operations on local main

In the final paired run on December 5, 2026, formatting a 1,024-column
table fell from 437.48 ms to 1.96 ms. The three-column median rose from
0.076 ms to 0.120 ms. An earlier paired run measured both table formatting
and frontmatter parsing on the fixtures below.

| Public operation | Input size | Baseline median (ms) | Candidate median (ms) | Speedup |
| --- | ---: | ---: | ---: | ---: |
| Format Table | 3 columns | 0.043 | 0.067 | 0.64× |
| Format Table | 64 columns | 1.95 | 0.125 | 15.52× |
| Format Table | 256 columns | 27.16 | 0.476 | 57.08× |
| Format Table | 1,024 columns | 442.63 | 1.78 | 248.67× |
| Parse frontmatter | 8 fields | 0.363 | 0.311 | 1.17× |
| Parse frontmatter | 256 fields | 26.51 | 4.96 | 5.34× |
| Parse frontmatter | 2,048 fields | 1,432.57 | 34.39 | 41.66× |
| Parse frontmatter | 8,192 fields | 21,790.92 | 136.54 | 159.59× |

The table used three rows, including a Unicode body row. The frontmatter fixture
used unique scalar keys and a document body. The probe checked the entire
replacement, its UTF-16 range and caret, or every parsed field's order, typed
value and raw source after each timed operation. Timings exclude fixture
construction, output checks, UI event handling, drawing, disk I/O and preview.

The previous table formatter scanned every delimiter cell while computing each
column's width and again while formatting each delimiter cell. The candidate
identifies the delimiter row once and accumulates widths in a single pass.
The previous frontmatter parser searched the source lines for each field and
looked up each scalar in Yams's ordered mapping. The candidate reads the
mapping's source positions and looks up scalar nodes only for date and tags
when their types require it.

## Reproduction

The baseline was `f917ff5d`. Both binaries ran on the same arm64 Mac with macOS
27.0 (26A428), Xcode 27.0 (27A5194q) and identical Debug dependency objects
for Yams 6.2.2, CYaml and SourceTextBuffers. MarkdownCore and the probe used
`swiftc -O -whole-module-optimization`. Each process ran sizes in ascending
order and took three samples per size. The four rounds ran baseline, candidate,
candidate, baseline. The table reports the median of all six samples per build
and size, including first-use costs. Submillisecond measurements are sensitive
to startup and host load. Repository tests were active during these final
rounds. An earlier four-round table run measured 167× at 1,024 columns and
a 0.021 ms increase at three columns. The exact ratios varied with host load.

Set `core` to `Packages/MarkdownCore` in the checkout being measured, and
`probe` to the candidate's `Scripts/daily-latency-probes/markdown-scaling.swift`.
Set `dependencies` to a single MarkdownCore `.build` directory produced by
`swift build` with Xcode's SwiftPM backend. Reuse it for both revisions.

```sh
swiftc -O -whole-module-optimization -I "$dependencies/debug" \
  -I "$dependencies/checkouts/Yams/Sources/CYaml/include" \
  -I "$core/Sources/SourceTextBuffers/include" \
  "$core"/Sources/MarkdownCore/*.swift "$probe" \
  "$dependencies/debug/Yams.o" "$dependencies/debug/CYaml.o" \
  "$dependencies/debug/SourceTextBuffers.o" -o "$binary"
"$binary" columns 3 64 256 1024
"$binary" fields 8 256 2048 8192
```

## Body edits with the inspector open

The macOS inspector used the whole document as its cache key when the opening
delimiter ended with CR alone. Changing the last body byte reparsed the same
YAML. MarkdownCore now uses its fence scanner for parsing, the inspector cache
key and the iOS body offset. A CR-only document parsed once across 500 body
edits, down from 501 parses including the initial load.

| Line ending | Approximate Unicode body size | Main µs/edit | Candidate µs/edit | Ratio |
| --- | ---: | ---: | ---: | ---: |
| LF | 4 KiB | 0.1571 | 0.1006 | 1.56× |
| LF | 1 MiB | 0.1502 | 0.0971 | 1.55× |
| CRLF | 4 KiB | 0.1550 | 0.0979 | 1.58× |
| CRLF | 1 MiB | 0.1575 | 0.0977 | 1.61× |
| CR | 4 KiB | 94.2698 | 0.1037 | 909× |
| CR | 1 MiB | 118.4381 | 0.1050 | 1,128× |

`Scripts/daily-latency-probes/frontmatter-body.swift` calls the production
`FrontmatterParseMemo.update` on two prebuilt native strings. Each row is the
median of ten 100-edit batch means across two runs per build in ABBA order.
Both builds used the same dependency objects, probe and compiler settings.
The timer includes checking the update return value. The probe verifies the
field value outside the timer. String construction, AppKit notifications and
painting fall outside this measurement. The earlier ABBA round overlapped
simulator startup and gave 5,368× for the 1 MiB CR case. Host load materially
affects the magnitude. Both rounds produced the same parse counts.

To reproduce, use the scaling compiler command above with
`-module-name MarkdownCore`, add the revision's `App/FrontmatterParseMemo.swift`
to the source inputs, and use the body-edit probe in place of the scaling
probe. Run each binary without arguments. Swift emits a self-import warning
because the probe and memo compile in the same optimized module as MarkdownCore.

After integrating the scanner, a separate three-sample run of the scaling
probe measured medians of 1.83 ms for 1,024 table columns and 128.86 ms for
8,192 fields. The original four-round comparison at the top of this report
uses its original paired samples.

## Project scope

At `f917ff5d`, 648 first-party implementation files contained 114,693 physical
lines. The count includes Swift, C, Objective-C, TypeScript, JavaScript and
CSS under `App`, `AppIOS`, package `Sources` and `preview-src/src`. It excludes
app resources, vendored TreeSitter grammars, tests, scripts and package
manifests. The candidate contains 113,948 lines on the same basis, a reduction
of 745 lines (0.65%). The two recovery store source files contained 434 lines
together. With their shared implementation, the three files contain 229.

| Changed implementation area | Main lines | Candidate lines | Change |
| --- | ---: | ---: | ---: |
| macOS app | 41,390 | 40,987 | −403 |
| MarkdownCore | 9,550 | 9,348 | −202 |
| iOS app | 12,164 | 12,099 | −65 |
| EditorKit | 13,001 | 12,948 | −53 |
| EditorKitIOS | 2,186 | 2,133 | −53 |
| PreviewKit | 6,322 | 6,353 | +31 |

The baseline and candidate counts come from a full recount of 648 and 652
files respectively, counting newline bytes. The five remaining implementation
areas contain 30,080 lines in both revisions.

No two implementation files at the baseline were byte-identical. An exact
match scan found 708 lines in repeated windows of 12 consecutive nonblank
implementation lines after trimming indentation and skipping comment lines.
This scan does not detect equivalent code with different identifiers or control
flow. The most prominent shared persistence code was in the two recovery
stores. Three AppKit field delegates now share committed-text publication
and literal source comparison. The find field owns focus receipts, the
replacement field tracks editor teardown, and the workspace field delegates
arrow and tab navigation to its existing callbacks. Tests exercise actual
Objective-C delegate dispatch availability, marked text and pending select-all.

The two native editors now use the same typed-text command mapping. macOS and
iOS also use one PreviewKit filename function for export. It accepts a string
frontmatter title, falls back to the document basename, and limits the stem to
200 UTF-8 bytes at a character boundary. HTML document metadata has its own
title policy.

## Table navigation and newline

The fixture has two columns, a header, a delimiter, and either four or 8,192
copies of `|茶|x|`. The numbers below use six samples per build in the same
baseline/candidate/candidate/baseline order as the earlier formatter probe.
Both executables used the final probe and identical dependency objects. The
timer covers `MarkdownEditing.apply` on a prebuilt native Swift string. Each
sample checked the complete edit, including the selected UTF-16 range. In the
cell-interior case, the expected result hands the newline back to the native
editor. UIKit/AppKit insertion, undo, layout and drawing occur outside the timer.

| Command | 4 rows, main → candidate (ms) | 8,192 rows, main → candidate (ms) | 8,192-row speedup |
| --- | ---: | ---: | ---: |
| Tab from the last header cell to the body | 0.0489 → 0.0175 | 23.7054 → 0.00513 | 4,625× |
| Tab across a middle body row | 0.0575 → 0.0272 | 29.8096 → 4.65337 | 6.41× |
| Tab across the last row | 0.0930 → 0.0264 | 38.7960 → 10.11460 | 3.84× |
| Enter inside a middle cell | 0.0549 → 0.0193 | 27.6862 → 0.00402 | 6,885× |
| Enter at the end of the last row | 0.1211 → 0.0220 | 32.3300 → 10.60719 | 3.05× |

Tab reads ahead through at most two rows. A body caret still needs an upward
scan to identify the first valid header and delimiter. Enter inside a cell
returns from the current row. Inserting a row still needs the widest row in
the table. Formatting 1,024 columns took 437.48 → 1.96 ms (223×) in this
round. The same executables measured 0.0761 → 0.1198 ms at three columns.
Small absolute timings varied across runs. A preceding candidate also parsed
8,192 YAML fields in 131.01 ms in a separate three-sample run.

```sh
for key in tab-head tab-middle tab-last enter-cell enter-end; do
    "$binary" "$key" 4 64 2048 8192
done
```

## Pairing a bracket in native text storage

Both native editors now validate a selection against the backing text storage's
UTF-16 length. An opening bracket at an empty selection needs no document
text. Skipping a matching closer reads one code unit, and wrapping a selection
reads the selected substring. Regression tests cover edits to the same storage
object, MDX-only closers, surrogate pairs, invalid selections and end of file.
An independent probe compared 8,500 valid combinations of file kind, typed
input and UTF-16 selection. The baseline and final outputs matched
byte-for-byte. On the candidate, each storage result also matched the string
result, including selections splitting a surrogate pair or combining sequence.

The probe updated one character of an `NSMutableAttributedString` before each
sample, proposed `(` through MarkdownCore, and checked the replacement and new
caret after the timer. A 2 MiB UTF-8 fixture repeated `a茶🫖` 262,144 times.
At UTF-16 offset 786,432 the median was 0.458 µs on `f917ff5d` and 0.083 µs
on the candidate. Both medians include 24 measured proposals across two
processes in ABBA order. These submicrosecond samples measure the proposal
only. They exclude keyboard delivery, mutation, undo registration and drawing.

The earlier candidate eagerly measured the Swift string's length and took
7.55 ms at the same storage offset. A separate fixture exercises the public
Swift `String` overload with a fresh native string on every sample. At the
same offset it took 0.25 µs on main and 3.70 ms on the final candidate.
The final overload validates the exact UTF-16 extent when the range cannot
be proved from the UTF-8 byte count. This is a measurable regression for
callers holding only a fresh Unicode string. At offset zero the final median
was 0.604 µs. The native editors use the storage overload.

The [evidence directory](../evidence/2026-12-05-markdown-core-scaling/)
includes both probes and TSV files with the raw samples from each of the
four rounds. Use the scaling compile command with `plainsong-native-pair-20261205.swift`
and add `-D STORAGE` for the candidate. For the plain string comparison use
`plainsong-pair-fresh-20261205.swift` for both builds.

## Durable local saves

The existing `Scripts/daily-latency-probes/save.swift` exercised the production
`MarkdownFileStore.save` for both checkouts. Each Debug process created new files,
loaded the current identity and digest, and saved eight successive versions of each.
The probe records versions 1 through 7, checks durable completion on every save,
and reopens the file to check its digest. Each final file was also compared
byte-for-byte with its fixture plus the last version marker. The inputs and
compiler flags matched across the four alternating processes (main, candidate,
candidate, main). The median includes 14 timed saves per file and build.

| Starting document | Main (ms) | Candidate (ms) |
| --- | ---: | ---: |
| 988 bytes | 2.045 | 2.245 |
| 91,486 bytes | 2.380 | 2.535 |
| 1,048,962 bytes | 7.370 | 6.705 |
| 10,489,620 bytes | 66.200 | 61.615 |

The writer implementation is shared by both revisions. The observed ratios
range from 0.91× to 1.10× under local filesystem and test load. These timings
cover durable local storage, excluding editor debounce and UI refresh.

## Architecture reviewed

| Subsystem | What constrains the implementation or measurement |
| --- | --- |
| MarkdownCore and SyntaxKit | Editor commands use UTF-16 offsets. The scanner reads native UTF-8 or bridged UTF-16. Regression tests compare ranges and parsed source across newline types, an optional BOM and EOF. |
| EditorKit, EditorKitIOS and app views | AppKit field editors and iOS text-input snapshots have different focus and composition lifetimes. The shared parser exposes the source prefix and body offset. Each platform owns when its input can be published. |
| WorkspaceCore, WorkspaceKit and WorkspaceKitIOS | Shared file semantics coexist with macOS durable writes and iOS coordinated documents. The two macOS recovery stores can share validation and ordering while retaining their existing record formats. Save latency includes synchronization and filesystem work. |
| PreviewKit, web preview and export | Native rendering requests cross the WebKit bridge. A parser benchmark ends before layout, and HTML/PDF export includes separate rendering and publication work. The earlier daily-interaction study measured these as distinct operations. |

The existing [`daily interaction measurements`](2026-12-01-daily-interaction-latency.md)
cover first render, preview edits, search, file saves and export on earlier
revisions. This change has no paired end-to-end measurement for those workflows.

## Correctness checks

| Input or transition | Verified behavior |
| --- | --- |
| CR-only body edits, mixed endings, closing fence at EOF | Body edits reuse the parse. Extending an EOF closer with ordinary text invalidates it and reports unclosed YAML. |
| BOM, Unicode content and padded fences | The core parser and fence scanner agree on ranges. Updating and inserting YAML retain the initial BOM and the exact body bytes. |
| Canonically equivalent spellings | The inspector republishes the literal changed YAML. Search and replacement fields propagate the changed string while leaving active IME composition intact. |
| A key-shaped line inside a quoted continuation | The parser looks up the actual YAML mapping entry. A continuation cannot supply the source spelling of a different field. |
| Unsupported compound YAML mapping keys | The inspector keeps the raw source and refuses writeback. |
| Find or editing range beyond the text | Range normalization handles oversized offsets and lengths, including `Int.max`, without overflowing. |
| Focus handoff, window changes and pending select-all | The find field advances the select-all receipt after a field editor receives the action. Cancellation of an old retry cannot clear a replacement task with the same request ID. |
| Enter at the end of a table header | The new row goes after the delimiter, retaining the header, original line terminators and trailing whitespace. |
| Tab and Shift-Tab | For every UTF-16 caret offset in LF, CR and CRLF fixtures, the selected cell agrees with the row parser, including padded, empty, escaped-pipe and Unicode cells. |
| Invalid ranges from a native editor | Editing and navigation reject negative or overflowing ranges. A zero-length caret at the document end is valid. Syntax painting intersects valid token ranges with the verified fragment. |
| Header cells containing only hyphens | A following delimiter with matching width establishes the table. Formatting preserves the hyphens and reverse Tab selects the header cell. Confirmed against the repository's web preview parser. |

A differential probe compared 140,592 complete command results over 720
generated documents. It exercised Tab, Shift-Tab, Enter and Format at every
UTF-16 caret offset with mixed line endings, Unicode, escaped pipes, malformed
delimiters and empty cells. Of these, 126,367 results were identical, 14,081
previously acted on a caret without a valid table, and 144 changed Enter to
insert after the header delimiter. A separate fixture reader checked the
header, delimiter, insertion offset, row text and resulting selection for
those 144 changes. To repeat the comparison, compile `plainsong-table-parity-20261205.swift`
with the scaling command against each revision and redirect each executable's
stdout to a TSV. Run `python3 check-table-parity.py baseline.tsv candidate.tsv`
from the evidence directory. For bracket pairing, use
`plainsong-native-pair-parity-20261205.swift`, compile with `-D STORAGE` on
the candidate, and compare the complete outputs using `cmp`.

The initial macOS host timed out connecting to the test daemon. The completed
hosted run is reported below. An earlier iPhone 17 Pro simulator run passed
three authoring cost cases, six projection cases and 17 frontmatter panel
cases. A separate simulator executable verified 16 frontmatter boundary
fixtures. Two Xcode-managed iOS launches failed during simulator preparation
and installation.

## Final package and platform verification

The following results describe the candidate based on `f917ff5d`. After
applying the changes to `2c421fec` for this PR, all 471 MarkdownCore tests
passed again. The Release keystroke-to-screen comparison is still pending.

| Test target | Discovered | Skipped | Failures |
| --- | ---: | ---: | ---: |
| MarkdownCore | 471 | 0 | 0 |
| EditorKit | 584 | 7 | 0 |
| PreviewKit | 260 | 3 | 0 |
| WorkspaceKit | 451 | 1 | 0 |
| SyntaxKit | 66 | 0 | 0 |
| WorkspaceCore | 35 | 0 | 0 |
| Web preview | 275 | 0 | 0 |

The macOS and iOS Debug test products built successfully. Direct AppKit
tests passed 19 focus-receipt cases, four real-window handoff/remount cases,
20 inspector/view cases, 56 recovery cases, two export filename cases, and
two workspace activation/selection provenance cases. A regression fixture
now retains the literal file URL returned by its root authority. Standardizing
the URL changed `/private/var` to `/var` and prevented the fixture from reaching
its range assertion.

Xcode ran the final app and performance test products on macOS. The
`PlainsongTests` target recorded 1,236 passes and 16 skips. `PerformanceTests`
recorded 39 passes and eight skips. Both targets had zero failures. The
hosted typing handler recorded maxima of 0.004 ms for plain Markdown,
0.658 ms for newline, 0.220 ms for a pair, 0.001 ms for plain MDX, and
0.268 ms for the JSX trigger. The budget is 16 ms. Keyboard-to-display
latency remains unmeasured. The two macOS UI runner attempts timed out
enabling automation before executing a case.

The iPhone 17 Pro simulator executed 75 selected cases from the final
products using a direct platform XCTest runner. All 28 app cases, 30 editor
cases and 17 MarkdownCore cases passed. These include the hyphen-only header,
current mutable storage, malformed highlights, edit authorization, IME
reconciliation and both export filename cases. The first process spent
about eleven minutes starting and loading frameworks before its first case.

The standard Xcode iOS configuration then completed on the same simulator.
Its result bundle recorded 865 passes, one skip and zero failures. The
75 direct cases overlap with this run and are reported separately. The
iOS scheme selects only `IOSDocumentContractTests` from MarkdownCore.
The table and storage cases also ran in the direct simulator suite and in
the full macOS package run. Physical-device behavior remains unmeasured.

| iOS scheme target | Discovered | Skipped | Failures |
| --- | ---: | ---: | ---: |
| PlainsongIOSTests | 468 | 1 | 0 |
| EditorKitIOSTests | 66 | 0 | 0 |
| WorkspaceKitIOSTests | 229 | 0 | 0 |
| MarkdownCoreTests | 2 | 0 | 0 |
| SyntaxKitTests | 66 | 0 | 0 |
| WorkspaceCoreTests | 35 | 0 | 0 |

The skipped case was `IOSReplaceAllMainActorProbeTests.testMeasureReplaceAllMainActorCost`.

SwiftFormat 0.64.7 checked all 61 changed Swift files. SwiftLint 0.65.1
reported 467 warnings and zero serious violations across 1,020 files.
The app-wide 100× speedup and 50% source reduction remain open.
