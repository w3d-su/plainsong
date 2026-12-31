#!/usr/bin/env bash
# Run npm ci in preview-src first. Optional arguments: seed and random document count.
set -euo pipefail
cd "$(dirname "$0")/.."
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

package=Packages/MarkdownCore
swift build --package-path "$package"
products="$(swift build --package-path "$package" --show-bin-path)"
objects=()
for module in MarkdownCore Yams CYaml SourceTextBuffers; do
    if [[ -f "$products/$module.o" ]]; then
        objects+=("$products/$module.o")
    else
        objects_file="$scratch/$module.objects"
        if ! find "$products/$module.build" -name '*.o' -type f -print0 > "$objects_file"; then
            echo "error: failed to enumerate object files for $module" >&2
            exit 1
        fi
        while IFS= read -r -d '' object; do objects+=("$object"); done < "$objects_file"
    fi
done
swiftc -I "$products" -I "$products/Modules" \
    -I "$package/Sources/SourceTextBuffers/include" \
    -I "$package/.build/checkouts/Yams/Sources/CYaml/include" \
    Scripts/line-breaks/convert.swift "${objects[@]}" -o "$scratch/convert"
node Scripts/line-breaks/check.mjs "$scratch/convert" "$@"
