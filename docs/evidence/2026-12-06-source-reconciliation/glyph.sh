#!/bin/bash
set -euo pipefail
work=${1:?Pass the directory produced by hosted.sh}
out=$(mktemp -d "$work/glyph.XXXXXX")
echo "Glyph results directory $out"
printf 'round\tbuild\tsample\telapsed_ns\n' > "$out/displayed.tsv"
for run in 1-base 2-candidate 3-candidate 4-base 5-candidate 6-base 7-base 8-candidate; do
    arm=${run#*-}
    specs=("$work/$arm"/PerformanceTests*.xctestrun)
    test "${#specs[@]}" -eq 1 && test -f "${specs[0]}"
    sysctl -n vm.loadavg > "$out/$run.load"
    xcodebuild -xctestrun "${specs[0]}" -destination 'platform=macOS,arch=arm64' \
        -parallel-testing-enabled NO -resultBundlePath "$out/$run.xcresult" \
        -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testFirstDisplayedGlyphAfterKeyEvent \
        test-without-building > "$out/$run.log" 2>&1
    if grep -q 'testFirstDisplayedGlyphAfterKeyEvent.*skipped (' "$out/$run.log"; then
        grep -F 'XCTSkip' "$out/$run.log" || true
        echo "WindowServer timing unavailable. See $out/$run.log"
        exit 77
    fi
    awk -v round="${run%%-*}" -v arm="$arm" '/^DISPLAYED_GLYPH_NS/ {print round,arm,$2,$3; count++}
        END {exit count != 10}' OFS='\t' "$out/$run.log" >> "$out/displayed.tsv"
done
