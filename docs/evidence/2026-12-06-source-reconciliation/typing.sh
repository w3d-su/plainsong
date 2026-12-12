#!/bin/bash
set -euo pipefail
work=${1:?Pass the directory produced by hosted.sh}
out=$(mktemp -d "$work/typing.XXXXXX")
echo "Typing results directory $out"
printf 'round\tbuild\tload_1m\tordinary_ms\tpair_ms\tmarked_max_ms\n' > "$out/typing.tsv"
failures=0
round=0
for arm in base candidate candidate base candidate base base candidate \
           candidate base base candidate base candidate candidate base; do
    round=$((round + 1))
    sleep "${TYPING_REST_SECONDS:-0}"
    specs=("$work/$arm"/PerformanceTests*.xctestrun)
    test "${#specs[@]}" -eq 1 && test -f "${specs[0]}"
    sysctl -n vm.loadavg > "$out/$round-$arm.load"
    if ! xcodebuild -xctestrun "${specs[0]}" -destination 'platform=macOS,arch=arm64' \
        -parallel-testing-enabled NO -resultBundlePath "$out/$round-$arm.xcresult" \
        -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
        test-without-building > "$out/$round-$arm.log" 2>&1; then
        failures=$((failures + 1))
    fi
    awk -v round="$round" -v arm="$arm" -v load="$(awk '{print $2}' "$out/$round-$arm.load")" \
        '/^WS3B PERF hosted public/ {print round, arm, load, $8, $11, $15; count++}
        END {exit count != 1}' OFS='\t' "$out/$round-$arm.log" >> "$out/typing.tsv" || failures=$((failures + 1))
done
test "$failures" -eq 0
