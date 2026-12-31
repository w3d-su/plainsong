# Integration on a newer main

This comparison uses the [same Release replay](../comparison/) with a newer main and the merged preview bundle. The first [plan](../comparison/plan.txt) applies. This [extension](plan.txt) predates the new builds and also includes every sustained short PDF deadline through 2,520 ms. See the [integration record](merge.json) for the generated file, three input blobs and build logs' checksums. Source build artifacts are separate for the PR snapshot and main integration.

The packaged helper scripts in this directory document the experiment. To reconstruct the integration, run a merge in an isolated checkout based on the named main and PR candidate. If only `App/Resources/preview/bundle.js` conflicts, keep the merged TypeScript and the complete fixtures and Swift bridge. Install the locked npm packages, run `make preview-bundle` twice, verify identical resources, then run `npm --prefix preview-src run typecheck` and `npm --prefix preview-src test`. Only the generated file should differ from the raw merge before resolving that conflict. There is no unresolved source conflict, dependency change or test harness overlay in the shipping code.

## Replay from the repository root

```sh
here=docs/evidence/2026-12-21-export-diagrams-and-input/comparison2
python3 -B "$here/report.py"
for table in directions phases overruns horizon
do
    python3 -B "$here/$table.py" | diff - "$here/$table.tsv"
done
```

The table definitions, paired bootstrap and inclusion rules are [documented with the original run](../comparison/README.md). Only the new manifests supply observations for this directory. The reports use the same four baseline and four candidate processes per series, with eight short and three full series. No timing or throughput threshold changed.
