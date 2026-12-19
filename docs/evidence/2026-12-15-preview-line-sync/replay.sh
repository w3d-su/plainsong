#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
destination=$(mktemp -d "${TMPDIR:-/tmp}/preview-lines.XXXXXXXX")
echo "Logs and build in $destination"
baseline=d0ac2773b6b08ba87ea78cb007277a01393ef1ed
candidate=${1:-HEAD}
git archive "$candidate" Packages/MarkdownCore Packages/PreviewKit App/Resources/preview | tar -x -C "$destination"
cp docs/evidence/2026-12-15-preview-line-sync/PreviewLineTiming.swift "$destination/Packages/PreviewKit/Tests/PreviewKitTests/"
package="$destination/Packages/PreviewKit"
swift build --package-path "$package" --build-tests -c release -Xswiftc -enable-testing --disable-index-store -j 2
echo "run,index,applied_ns,rendered_ns" > "$destination/samples.csv"
for run in baseline1 candidate1 candidate2 baseline2; do
    revision=$candidate
    if [[ $run == baseline* ]]; then revision=$baseline; fi
    git archive "$revision" App/Resources/preview | tar -x -C "$destination"
    shasum -a 256 "$destination/App/Resources/preview/bundle.js"
    swift test --package-path "$package" -c release --skip-build --filter PreviewLineTiming.testNestedTyping | tee "$destination/$run.log"
    test "$(grep -c '^LINE_TIMING ' "$destination/$run.log")" = 30
    awk -v run="$run" '/^LINE_TIMING / {print run "," $2 "," $3 "," $4}' "$destination/$run.log" >> "$destination/samples.csv"
done
