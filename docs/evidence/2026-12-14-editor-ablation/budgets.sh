#!/bin/bash
set -eu
cd "$(dirname "$0")"
for arm in "$@"; do
 for test in PerformanceBudgetTests/testTypingLatencyStaysUnderFrameBudget \
   PerformanceBudgetTests/testVisibleRangeHighlightUpdateAfterEditStaysUnderBudgetForLargeMarkdownAndMDX \
   PerformanceBudgetTests/testVisibleRangeHighlightUpdateAtTheEndOfLargeMarkdownStaysUnderBudget \
   AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
   AppBackedEditorPerformanceTests/testHostedAppStateStaleIMEReplacementBoundariesPreserveExactUTF16 \
   AppBackedEditorPerformanceTests/testAuthorizedDocumentPublicationInvariantsStayWithinFrameBudgetForOneMiBSource; do
    echo "$arm $test"
    prefix="budget-$arm-${test#*/}"
    xcrun xctest -XCTest "$test" "$arm/PerformanceTests.xctest" > "$prefix.out" 2> "$prefix.err"
    grep -q "Test Case .* ${test#*/}]. passed" "$prefix.err"
    grep -q 'Executed 1 test, with 0 failures' "$prefix.err"
    grep -E 'Executed |error: -\[|PERF ' "$prefix.out" "$prefix.err" | cut -c1-250 || true
 done
done
for i in {1..6}; do
 xcrun xctest -XCTest AppBackedEditorPerformanceTests/testHostedTypingSchedulesOneHighlightForAnUnchangedViewport candidate/PerformanceTests.xctest > "schedule-$i.out" 2> "schedule-$i.err"
 grep -q 'Executed 1 test, with 0 failures' "schedule-$i.err"
done
grep -c 'Executed 1 test, with 0 failures' schedule-*.err
