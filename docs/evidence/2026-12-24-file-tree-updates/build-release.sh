#!/bin/bash
# build-release.sh <checkout> <work folder> <name>
#
# Release build of one checkout, copied to <work folder>/<name>.app and signed under its own bundle identifier,
# so it keeps its own preferences and is never mistaken for an installed Plainsong.
src=$(cd "$1" && pwd) || exit 1; work=$(cd "$2" && pwd) || exit 1; app=$work/$3.app; data=$work/derived-$3
free=$(df -m "$work" | awk 'NR>1 {print $4}'); [ "$free" -lt 4500 ] && { echo "only $free MB free, not building"; exit 1; }
(cd "$src" && Scripts/generate-project.sh) > "$work/build-$3.log" 2>&1 || { tail -5 "$work/build-$3.log"; exit 1; }
xcodebuild -project "$src/Plainsong.xcodeproj" -scheme Plainsong -configuration Release -derivedDataPath "$data" \
  -destination 'platform=macOS,arch=arm64' -onlyUsePackageVersionsFromResolvedFile ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO DEBUG_INFORMATION_FORMAT=dwarf PLAINSONG_STRIP_SHIPPED_BINARY=NO \
  build >> "$work/build-$3.log" 2>&1
code=$?
if [ $code -eq 0 ]; then
  rm -rf "$app"; cp -Rc "$data/Build/Products/Release/Plainsong.app" "$app"
  plutil -replace CFBundleIdentifier -string app.plainsong.perfprobe "$app/Contents/Info.plist"
  codesign -f --deep -s - "$app" 2> /dev/null; codesign -v "$app" || code=1
fi
rm -rf "$data"
echo "$3: $(git -C "$src" rev-parse HEAD), $(git -C "$src" status --porcelain -- App Packages project.yml | wc -l | tr -d ' ') uncommitted source files, exit $code"
grep -E "error:|\*\* BUILD" "$work/build-$3.log" | sort -u | head
exit $code
