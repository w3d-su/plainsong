#!/bin/bash
set -euo pipefail
evidence=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$evidence" rev-parse --show-toplevel)
pin=c7190300d5956f7668ce1a39a5798f2045f3da47
scan=88b42c727d6f680ca8e1a5d1e469b28e7a5a6110
candidate=57d1cfcdde753c23c86e5942efd55061b343ef70
case "${1:-final}" in
    final)
        builds=(base scan candidate)
        rounds=(base scan candidate candidate scan base scan candidate base base candidate scan candidate base scan scan base candidate)
        ;;
    scan)
        builds=(base scan)
        rounds=(base scan scan base)
        ;;
    *) echo "Usage: bash host.sh [final|scan]" >&2; exit 2 ;;
esac
work=$(mktemp -d "${TMPDIR:-/tmp}/math-hosted.XXXXXX")
echo "Results $work"
mkdir -p "$work/source" "$work/derived"
git -C "$repo" archive "$pin" | tar -x -C "$work/source"
cp "$evidence/MathMenuProbe.swift" "$work/source/PerformanceTests/"
cd "$work/source"
Scripts/generate-project.sh
if [[ -n "${PLAINSONG_SOURCE_PACKAGES:-}" ]]; then
    cp -cR "$PLAINSONG_SOURCE_PACKAGES" "$work/derived/SourcePackages"
fi
for arm in "${builds[@]}"; do
    case "$arm" in
        base) revision="$pin" ;;
        scan) revision="$scan" ;;
        candidate) revision="$candidate" ;;
    esac
    for file in Packages/MarkdownCore/Sources/MarkdownCore/{MathEditing,MathInsertionContext}.swift \
                Packages/EditorKit/Sources/EditorKit/EditingBehaviorsSupport{,+Math}.swift; do
        git -C "$repo" show "$revision:$file" > "$file"
    done
    xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
        -destination 'platform=macOS,arch=arm64' -derivedDataPath "$work/derived" -onlyUsePackageVersionsFromResolvedFile -jobs 2 \
        ENABLE_TESTABILITY=YES 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG' \
        ONLY_ACTIVE_ARCH=YES COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf \
        build-for-testing > "$work/build-$arm.log" 2>&1
    cp -cR "$work/derived/Build/Products" "$work/$arm"
done
printf 'round\tarm\tfile\tcommand\tsample\telapsed_ns\n' > "$work/samples.tsv"
round=0
for arm in "${rounds[@]}"; do
    round=$((round + 1))
    run="$round-$arm"
    specs=("$work/$arm"/PerformanceTests*.xctestrun)
    xcodebuild -xctestrun "${specs[0]}" -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
        -resultBundlePath "$work/$run.xcresult" \
        -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testMathMenuPublishesTheExpectedEdit \
        test-without-building > "$work/$run.log" 2>&1
    awk -v round="$round" -v arm="$arm" '/^MATH_MENU /{print round,arm,$2,$3,$4,$5;n++} END{exit n!=12}' OFS='\t' "$work/$run.log" >> "$work/samples.tsv"
done
if [[ "${1:-final}" == final ]]; then
    python3 "$evidence/summarize-menu.py" "$work/samples.tsv"
fi
