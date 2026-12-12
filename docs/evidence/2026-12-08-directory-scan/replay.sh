#!/bin/bash
set -euo pipefail
repo=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
base=e9eb49d39e1ecc43cb9f0ee49a6f08582fdab331
head=$(git -C "$repo" rev-parse "${1:-HEAD}^{commit}")
out=$(mktemp -d)
echo "Results $out"
for revision in "$base" "$head"; do
    dir="$out/$revision"
    mkdir -p "$dir/Sources/Scan"
    git -C "$repo" archive "$revision" Packages/{MarkdownCore,WorkspaceCore,WorkspaceKit} | tar -x -C "$dir"
    git -C "$repo" show "$base:Scripts/daily-latency-probes/scan.swift" > "$dir/Sources/Scan/main.swift"
    cat > "$dir/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Scan", platforms: [.macOS(.v14)],
                      dependencies: [.package(path: "Packages/WorkspaceKit")],
                      targets: [.executableTarget(name: "Scan", dependencies: ["WorkspaceKit"])])
SWIFT
    cp "$dir/Packages/WorkspaceKit/Package.resolved" "$dir/Package.resolved"
    swift build --package-path "$dir" --force-resolved-versions -c release -j 2 > "$dir/build.log" 2>&1
done
for arm in base candidate candidate base; do
    revision=$base
    if [[ $arm == candidate ]]; then revision=$head; fi
    run=$(mktemp -d "$out/$arm.XXXXXX")
    "$out/$revision/.build/release/Scan" "$run/site" | tee "$run/samples.log"
    test "$(grep -c '^all=0 ' "$run/samples.log")" -eq 5
    test "$(grep -c '^all=1 ' "$run/samples.log")" -eq 5
done
