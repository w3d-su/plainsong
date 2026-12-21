#!/bin/bash
set -euo pipefail
root="$PWD"
python3 deferred.py prepare
cd ab
xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release \
  -destination 'platform=macOS,arch=arm64' -onlyUsePackageVersionsFromResolvedFile \
  -clonedSourcePackagesDirPath "$root/SourcePackages" -derivedDataPath "$root/ab-dd" \
  -jobs 4 ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES ARCHS=arm64 build-for-testing > ../build-trace.log 2>&1
cd "$root"
bash link-tests.sh ab
python3 deferred.py trace
python3 deferred.py report trace.tsv
