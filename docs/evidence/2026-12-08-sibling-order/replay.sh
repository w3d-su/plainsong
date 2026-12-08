#!/bin/bash
set -euo pipefail
repo=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
base=e9eb49d39e1ecc43cb9f0ee49a6f08582fdab331
candidate=$(git -C "$repo" rev-parse "${1:-HEAD}^{commit}")
out=$(mktemp -d)
echo "Results $out"
for rev in "$base" "$candidate"; do
    dir="$out/$rev"
    mkdir -p "$dir"
    git -C "$repo" archive "$rev" Packages/{WorkspaceCore,MarkdownCore} | tar -x -C "$dir"
    package="$dir/Packages/WorkspaceCore"
    cat > "$package/Tests/WorkspaceCoreTests/SiblingOrderProbeTests.swift" <<'SWIFT'
import Foundation
import WorkspaceCore
import XCTest

final class SiblingOrderProbeTests: XCTestCase {
    func testPermutedSiblings() {
        for parent in ["folder", "東京"] {
            let indices = (0..<2000).map { $0 * 877 % 2000 }
            var entries = indices.map { i in
                WorkspacePureEntry(relativePath: "\(parent)/post-\(i).md", kind: .markdown,
                                   identity: "post-\(i)", contentModificationDate: nil, sidecarIndex: i)
            }
            entries.append(.init(relativePath: parent, kind: .directory, identity: "parent",
                                 contentModificationDate: nil, sidecarIndex: 2000))
            for sample in 0..<5 {
                let start = DispatchTime.now().uptimeNanoseconds
                let tree = WorkspacePureTree.reconcile(previousExpandedNodeIDs: [], previousSelectedNodeID: nil,
                                                       entries: entries, options: .init(showAllFiles: false))
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertEqual(tree.root.children.first?.children.map(\.sidecarIndex), Array(0..<2000))
                if sample > 0 { print("sibling-order", parent, sample, elapsed) }
            }
        }
    }
}
SWIFT
    swift build --package-path "$package" --force-resolved-versions -c release --build-tests -j 2 > "$dir/build.log" 2>&1
done
for rev in "$base" "$candidate" "$candidate" "$base"; do
    log=$(mktemp "$out/$rev/run.XXXXXX")
    swift test --package-path "$out/$rev/Packages/WorkspaceCore" -c release --skip-build \
        --filter SiblingOrderProbeTests/testPermutedSiblings > "$log" 2>&1
    test "$(grep -c '^sibling-order ' "$log")" -eq 8
    grep '^sibling-order ' "$log"
done
