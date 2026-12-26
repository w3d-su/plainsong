#!/bin/bash
# Run from a checkout containing the old PR commit. Use a new disposable destination.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
series=${1:?first or crossed}
case "$series" in
    first) patch=diagnostic-first ;;
    crossed) patch=diagnostic ;;
    *) exit 2 ;;
esac
mkdir "${2:?new directory}"
dest=$(cd "$2" && pwd)
git clone -q --no-checkout --shared --local . "$dest/src"
cd "$dest/src"
git checkout -q --detach 489175a492a57ec47fc6bf2f332014f70378c96f
gzip -dc "$here/base.patch.gz" | git apply --index
gzip -dc "$here/$patch.patch.gz" | git apply
git diff --binary -- App Packages project.yml > "$dest/diff.before"
if [ "${3:-}" = --source-only ]; then exit 0; fi
make generate > "$dest/generate.log" 2>&1
xcodebuild -project Plainsong.xcodeproj -scheme RenderPhaseProbe -configuration Release \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath "$dest/build" -jobs 2 \
    -onlyUsePackageVersionsFromResolvedFile -skipPackageUpdates MARKETING_VERSION=0.1.0 \
    CURRENT_PROJECT_VERSION=337 PLAINSONG_UPDATES_ENABLED=YES CODE_SIGN_STYLE=Automatic \
    CODE_SIGN_IDENTITY=- PLAINSONG_STRIP_SHIPPED_BINARY=YES ONLY_ACTIVE_ARCH=YES \
    COMPILER_INDEX_STORE_ENABLE=NO build > "$dest/build.log" 2>&1
git diff --binary -- App Packages project.yml | cmp - "$dest/diff.before"
renderer="$dest/build/Build/Products/Release/PlainsongPDFRenderer"
python3 -B Scripts/verify-pdf-renderer.py "$renderer"
codesign --verify --strict "$renderer"
test "$(lipo -archs "$renderer")" = arm64
