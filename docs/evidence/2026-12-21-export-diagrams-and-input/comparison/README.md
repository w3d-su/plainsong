# Release input comparison

This experiment keeps the pilot and diagnostic builds out of the formal samples. The [plan](plan.txt) fixes 11 interleaved series and the order within each series. The [pilot](pilot/) is the earlier trial with eager AppKit initialization. The first and following publications, active input and matched sustained input use independent denominators. Every main and integrated launch exported PDF and HTML with and without editing another document.

## Replay the tables

Use a checkout with the referenced Git objects. These commands use only the archived data, Python and Git. The bootstrap takes longer than the exact reports.

```sh
here=docs/evidence/2026-12-21-export-diagrams-and-input/comparison
python3 -B "$here/report.py" --pilot
python3 -B "$here/report.py"
python3 -B "$here/overruns.py" | diff - "$here/overruns.tsv"
python3 -B "$here/horizon.py" | diff - "$here/horizon.tsv"
python3 -B "$here/phases.py" | diff - "$here/phases.tsv"
python3 -B "$here/directions.py" | diff - "$here/directions.tsv"
```

* The two report invocations replay each archive using [the existing analysis](../../2026-12-15-pdf-export-input/compare.py) and [the previous pairing rule](../../2026-12-20-export-render-and-typing/paired-input.py). Each manifest pins the products, 38 test files, fixture, build command, load, stdout, stderr when captured separately and timing rows. The original host path is replaced by a fixed scratch path. The pilot and formal arms were built separately.
* [All active inputs](active.tsv) counts each launch's own deadlines through completion. The first pair is at 40 and 120 ms. The idle control has no export. [End-to-end costs](costs.tsv) lists the median stage times in each series. Each stage is measured from the same origin. Compute differences from the original samples.
* [Paired input](paired.tsv) uses only the identical scheduled Return and Backspace inputs from index two, while both launches in the pair are still exporting. Each event remains in the sample even if dispatch or display occurs after completion. The arm named `pdf` in raw logs and `fix` in paired tables is the integrated candidate for both products.
* [Completion intervals](finish.tsv) include any remaining join, ownership revalidation, the final write and completion feedback. `keysDueInside` counts inputs due from artifact readiness up to but excluding completion.
* [Late events](late.tsv) includes all active deadlines reaching 16 ms. [Time relative to the write](overruns.tsv) identifies which ones are also in the sustained paired data. A positive `beforeReady` means the deadline preceded the prepared artifact. The handler includes OS calls. `handlerCPU` counts CPU time only. These probes end at the host's display request and do not measure physical key-to-screen time.
* [Direction and spread](directions.tsv) is a supplemental sensitivity analysis. For each size, draw 10,000 resamples of whole adjacent pairs with replacement, retaining every matched input in the selected pair. Summarize candidate minus main in ms. The percentile bounds use empirical ranks 250 and 9750. `delta` is a difference of pooled quantiles and can differ from the median of event differences. These descriptive intervals neither adjust the gates nor establish equivalence. All measurements share a machine.

### Completion-independent follow-up

After seeing five late Return events outside the common exposure window, I added a [fixed horizon analysis](horizon.tsv). It keeps all 32 scheduled short-PDF deadlines through 2,520 ms in each launch, including events after both exports have finished. `sustained30` omits only the first two keys. `mainOnly` and `fixOnly` identify the arm still exporting on the corresponding deadline. `both` requires both active and `neither` counts events after both ended. The last two columns give the median candidate-minus-main event difference and the count of larger candidate durations. Per-deadline rows pool that single scheduled key across all launches. This post hoc check uses the original timing records. The primary paired comparison and gates are unchanged.

## Run the same comparison on another checkout

The compressed launch scripts are the actual measurement inputs. Unpack them in a new directory outside the checkout or under ignored `build/`. Keep the original indexes untouched. The historical wrapper expects a disposable clean checkout of the PR head with the candidate patch applied unstaged, and a copyable `build/pdf-focused/SourcePackages` matching the pinned packages. It assembles a local snapshot with a temporary index and computes the integration in a disposable clone. The ephemeral Git IDs include local metadata. Check the source hashes for reproducibility. Report-only changes may change tree identities.

```sh
set -euo pipefail
here=docs/evidence/2026-12-21-export-diagrams-and-input/comparison
work=$(mktemp -d)
for name in export-tree.sh bench.py archive.py refs.start; do
  gzip -dc "$here/$name.gz" >"$work/$name"
done
cp "$here"/plan.{txt,sha256} "$work/"
(cd "$work" && shasum -a 256 -c plan.sha256)
bash "$work/export-tree.sh" run
series=(short-1 short-2 full-1 short-3 short-4 full-2 short-5 short-6 full-3 short-7 short-8)
python3 -B -u "$work/bench.py" run build "${series[@]}"
python3 -B "$work/archive.py" run "$work/replay" "${series[@]}"
python3 -B "$here/report.py" --inputs "$work/replay" --output "$work/recalculated"
```

The launcher uses the existing shared Xcode lock, waits for an entry load no higher than 6, requires each process to enter at no more than 14, validates the source, signature and compiled test identity, and keeps stderr separate. For committed changes or a different base use the [documented comparison interface](../../2026-12-15-pdf-export-input/README.md). Rebuilding on other hardware produces a new series.

The phase replay keeps all 32 common deadlines for short PDF. It reports time relative to each export completion and separates dispatch delay, handler, remaining update, host CPU and elapsed time outside the CPU. The paired groups use the same absolute deadlines. Time bins referenced to completion have different membership between arms. The final five columns describe only the keys at or above 16 ms.
