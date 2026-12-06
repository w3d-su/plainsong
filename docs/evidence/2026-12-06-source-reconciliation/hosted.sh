#!/bin/bash
set -euo pipefail
evidence=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$evidence" rev-parse --show-toplevel)
pin=c7190300d5956f7668ce1a39a5798f2045f3da47
file=Packages/MarkdownCore/Sources/MarkdownCore/ExactSourceReconciliation.swift
candidate=dfda2aedf12fcb08d4af00768562bc5b3e3e101c
work=$(mktemp -d "${TMPDIR:-/tmp}/plainsong-hosted-reconcile.XXXXXX")
echo "Hosted replay directory $work"
mkdir "$work/source"
git -C "$repo" archive "$pin" | tar -x -C "$work/source"
cd "$work/source"
cp "$evidence/StalePublicationProbe.swift" "$evidence/DisplayedGlyphProbe.swift" PerformanceTests/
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
        ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf \
        build-for-testing > "$work/build-$arm.log" 2>&1
    cp -cR "$derived/Build/Products" "$work/$arm"
done
printf 'round\tbuild\tedit\tsample\telapsed_ns\n' > "$work/publications.tsv"
for run in 1-base 2-candidate 3-candidate 4-base; do
    arm=${run#*-}
    specs=("$work/$arm"/PerformanceTests*.xctestrun)
    test "${#specs[@]}" -eq 1 && test -f "${specs[0]}"
    xcodebuild -xctestrun "${specs[0]}" -destination 'platform=macOS,arch=arm64' \
        -resultBundlePath "$work/$run.xcresult" -parallel-testing-enabled NO \
        -only-testing:PerformanceTests/StalePublicationProbe \
        test-without-building > "$work/$run.log" 2>&1
    test "$(grep -c '^STALE_PUBLICATION delete-50000 ' "$work/$run.log")" -eq 3
    test "$(grep -c '^STALE_PUBLICATION replace-1000 ' "$work/$run.log")" -eq 3
    awk -v round="${run%%-*}" -v arm="$arm" '/^STALE_PUBLICATION / {print round, arm, $2, $3, $4}' \
        OFS='\t' "$work/$run.log" >> "$work/publications.tsv"
    grep -E 'STALE_PUBLICATION |Executed 2 tests, with 0 failures' "$work/$run.log"
done
