#!/bin/bash
set -euo pipefail

compiler=$(xcrun --find swift)
libraries="$(dirname "$compiler")/../lib/swift/host"
contract_sources=$(swift package --package-path Packages/PreviewKit describe --type json |
    python3 -c 'import json,sys; target, = (t for t in json.load(sys.stdin)["targets"] if t["name"] == "PreviewKitContracts"); print("\n".join("Packages/PreviewKit/" + target["path"] + "/" + name for name in target["sources"]))')
export PLAINSONG_CONTRACT_SOURCES="$contract_sources"
driver=("$compiler" -I "$libraries" -L "$libraries" -Xlinker -rpath -Xlinker "$libraries"
        "$PWD/Scripts/check-source-boundaries.swift")
if [[ "${1:-}" == "--self-test" ]]; then
    scratch=$(mktemp -d)
    trap 'rm -rf "$scratch"' EXIT
    contract=${contract_sources%%$'\n'*}
    core=Packages/MarkdownCore/Sources/MarkdownCore/Sample.swift
    cd "$scratch"
    mkdir -p "$(dirname "$core")" "$(dirname "$contract")" App
    cat > "$core" <<'SWIFT'
#if os(Windows)
@preconcurrency import struct AppKit.NSRect
#endif
SWIFT
    echo 'internal import WorkspaceKitIOS' > "$contract"
    cat > App/Sample.swift <<'SWIFT'
let example = "DispatchQueue.global()"
// DispatchQueue.global()
Dispatch.DispatchQueue
    .global(qos: .utility).async {}
SWIFT
    if "${driver[@]}" "$core" "$contract" App/Sample.swift > diagnostics; then
        exit 1
    fi
    grep -q 'MarkdownCore imports AppKit' diagnostics
    grep -q 'PreviewKitContracts imports WorkspaceKitIOS' diagnostics
    grep -q 'use structured concurrency' diagnostics
    [[ "$(wc -l < diagnostics)" -eq 3 ]]
    exit
fi
git ls-files -co --exclude-standard -z -- 'App/*.swift' 'AppIOS/*.swift' 'Packages/*/Sources/*.swift' |
    xargs -0 "${driver[@]}"
