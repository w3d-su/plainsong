#!/bin/bash
set -euo pipefail
evidence=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$evidence" rev-parse --show-toplevel)
pin=2c421fec9564edc4613262b1402351709e638080
file=Packages/MarkdownCore/Sources/MarkdownCore/ExactSourceReconciliation.swift
candidate=f73b4997aa057ebdbd01419e914b8327937e1da5
work=$(mktemp -d "${TMPDIR:-/tmp}/plainsong-hosted-reconcile.XXXXXX")
echo "Hosted replay directory $work"
mkdir "$work/source"
git -C "$repo" archive "$pin" | tar -x -C "$work/source"
cd "$work/source"
cp "$evidence/StalePublicationProbe.swift" PerformanceTests/
Scripts/generate-project.sh
derived="$work/derived"
mkdir -p "$derived"
if [[ -n "${SOURCE_PACKAGES:-}" ]]; then cp -cR "$SOURCE_PACKAGES" "$derived/SourcePackages"; fi
if [[ -n "${MODULE_CACHE:-}" ]]; then cp -cR "$MODULE_CACHE" "$derived/ModuleCache.noindex"; fi
for arm in base candidate; do
    if [[ "$arm" = candidate ]]; then
        if git -C "$repo" cat-file -e "$candidate^{blob}" 2>/dev/null; then
            git -C "$repo" cat-file blob "$candidate" > "$file"
        else
            cp "$repo/$file" "$file"
        fi
        test "$(git hash-object "$file")" = "$candidate"
    fi
    xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
        -destination 'platform=macOS,arch=arm64' -derivedDataPath "$derived" -onlyUsePackageVersionsFromResolvedFile -jobs 2 \
        ENABLE_TESTABILITY=YES 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG' \
        COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf \
        build-for-testing > "$work/build-$arm.log" 2>&1
    cp -cR "$derived/Build/Products" "$work/$arm"
done
printf 'round\tbuild\tsample\telapsed_ns\n' > "$work/publications.tsv"
for run in 1-base 2-candidate 3-candidate 4-base; do
    arm=${run#*-}
    specs=("$work/$arm"/PerformanceTests*.xctestrun)
    test "${#specs[@]}" -eq 1 && test -f "${specs[0]}"
    xcodebuild -xctestrun "${specs[0]}" -destination 'platform=macOS,arch=arm64' \
        -resultBundlePath "$work/$run.xcresult" -parallel-testing-enabled NO \
        -only-testing:PerformanceTests/StalePublicationProbe/testStaleDeletionAtPublicationBoundary \
        -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget \
        test-without-building > "$work/$run.log" 2>&1
    test "$(grep -c '^STALE_PUBLICATION_50000_NS' "$work/$run.log")" -eq 3
    grep -q 'WS3B PERF hosted public' "$work/$run.log"
    awk -v round="${run%%-*}" -v arm="$arm" '/^STALE_PUBLICATION_50000_NS/ {print round, arm, $2, $3}' \
        OFS='\t' "$work/$run.log" >> "$work/publications.tsv"
    grep -E 'STALE_PUBLICATION_50000_NS|WS3B PERF hosted public|Executed 2 tests, with 0 failures' "$work/$run.log"
done
bash "$evidence/typing.sh" "$work"
