#!/bin/bash
set -euo pipefail

pdf_first=0
expected_first=html
if [[ $# == 1 && $1 == --pdf-first ]]; then
    pdf_first=1
    expected_first=pdf
elif [[ $# != 0 ]]; then
    echo "Usage: bash replay.sh [--pdf-first]" >&2
    exit 2
fi

evidence="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$evidence/../../.." && pwd)"
base=c8eda469a28c9f457c3e6eb58aaa18e139c6b727
mkdir -p "$root/build"
scratch="$(mktemp -d "$root/build/export-input.XXXXXXXX")"
echo "Release comparison in $scratch"
mkdir "$scratch/source"
git -C "$root" archive "$base" | tar -xf - -C "$scratch/source"
cd "$scratch/source"
cp "$root/PerformanceTests/AppBackedEditorPerformanceTests+ExportInput.swift" PerformanceTests/
settings=(-destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO
    -derivedDataPath "$scratch/DD" -jobs 4)

build_arm() {
    local arm="$1"
    make generate
    xcodebuild -project "$PWD/Plainsong.xcodeproj" -scheme PerformanceTests -configuration Release \
        -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates -clonedSourcePackagesDirPath "$scratch/SourcePackages" \
        -packageCachePath "$scratch/SPMCache" "${settings[@]}" ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES \
        ARCHS=arm64 COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf build-for-testing \
        >"$scratch/build-$arm.log" 2>&1
    mkdir "$scratch/$arm"
    cp -cR "$scratch/DD/Build/Products/Release" "$scratch/$arm/"
    cp "$scratch/DD"/Build/Products/PerformanceTests_*.xctestrun "$scratch/$arm/"
}

build_arm before
for file in App/AppState+ExportHTML.swift App/AppState+ExportPDF.swift \
    Packages/PreviewKit/Sources/PreviewKit/PreviewHTMLExportResult+Omissions.swift; do
    cp "$root/$file" "$file"
done
build_arm after
test_binary=Release/Plainsong.app/Contents/PlugIns/PerformanceTests.xctest/Contents/MacOS/PerformanceTests
cmp "$scratch/before/$test_binary" "$scratch/after/$test_binary"

logs=()
launch=0
for arm in before after after before after before before after; do
    launch=$((launch + 1))
    log="$scratch/full-$arm-$launch.log"
    echo "Launch $launch $arm"
    TEST_RUNNER_PLAINSONG_EXPORT_INPUT=1 TEST_RUNNER_PLAINSONG_EXPORT_PDF_FIRST="$pdf_first" \
        xcodebuild -xctestrun "$scratch/$arm"/PerformanceTests_*.xctestrun \
        "${settings[@]}" test-without-building \
        -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testReturnAndBackspaceDuringExport \
        >"$log" 2>&1
    first_product=$(awk -F 'EXPORT_INPUT source ' '/EXPORT_INPUT source / {split($2, fields, " "); print fields[1]; exit}' "$log")
    test "$first_product" = "$expected_first"
    logs+=("$log")
done
python3 "$evidence/summarize.py" --archive "$scratch/samples.txt.gz" "${logs[@]}"
