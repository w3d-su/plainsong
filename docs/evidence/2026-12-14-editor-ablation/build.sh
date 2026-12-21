#!/bin/bash
set -eu
root="$(cd "$(dirname "$0")" && pwd)"
for arm in "$@"; do
 cd "$root/$arm"
 cp ../ReviewTyping.swift PerformanceTests/
 sed -i '' 's/width: 800, height: 240/width: 800, height: 840/' PerformanceTests/AppBackedEditorPerformanceTestSupport.swift
 if [[ ! -e preview-src/node_modules && -d "${NODE_SOURCE:-/none}" ]]; then cp -cR "$NODE_SOURCE" preview-src/node_modules; fi
 make generate
 xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration Release -destination 'platform=macOS,arch=arm64' -onlyUsePackageVersionsFromResolvedFile -clonedSourcePackagesDirPath "$root/SourcePackages" -derivedDataPath "$root/$arm-dd" -jobs 4 ENABLE_TESTABILITY=YES ONLY_ACTIVE_ARCH=YES ARCHS=arm64 build-for-testing >"$root/build-$arm.log" 2>&1 || { tail -35 "$root/build-$arm.log"; exit 1; }
 bash ../link-tests.sh "$arm"
 cp -cR "$root/$arm-dd/Build/Products/Release/Plainsong.app/Contents/PlugIns/PerformanceTests.xctest/Contents/Resources" PerformanceTests.xctest/Contents/
 echo "$arm ready"
done
