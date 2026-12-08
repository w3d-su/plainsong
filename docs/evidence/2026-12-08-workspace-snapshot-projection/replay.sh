#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
out=$(mktemp -d)
echo "Results $out"
for revision in e9eb49d39e1ecc43cb9f0ee49a6f08582fdab331 "$(git -C "$repo" rev-parse "${1:-HEAD}^{commit}")"; do
    source="$out/$revision"
    mkdir -p "$source"
    git -C "$repo" archive "$revision" Packages/MarkdownCore Packages/WorkspaceCore Packages/WorkspaceKit/{Package.swift,Package.resolved,Sources} | tar -x -C "$source"
    package="$source/Packages/WorkspaceKit"
    mkdir -p "$package/Tests/WorkspaceKitTests"
    cp "$here/SnapshotProjectionProbe.swift" "$package/Tests/WorkspaceKitTests/"
    swift test --package-path "$package" --force-resolved-versions -c release -j 2 --list-tests > "$source/discovery.log" 2>&1
    for name in testCapturedSnapshot testDirectoryCaptureAndTree; do
        grep -q "SnapshotProjectionProbe.$name" "$source/discovery.log"
    done
done
for arm in base candidate candidate base; do
    revision=e9eb49d39e1ecc43cb9f0ee49a6f08582fdab331
    if [[ "$arm" == candidate ]]; then revision=$(git -C "$repo" rev-parse "${1:-HEAD}^{commit}"); fi
    log=$(mktemp "$out/$arm.XXXXXX")
    swift test --package-path "$out/$revision/Packages/WorkspaceKit" -c release --skip-build --filter SnapshotProjectionProbe > "$log" 2>&1
    grep -q "Executed 2 tests, with 0 failures" "$log"
    grep -E '^(PROJECTION|DIRECTORY)' "$log" | sed "s/^/$arm /"
done
