#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$here" rev-parse --show-toplevel)
base=e9eb49d39e1ecc43cb9f0ee49a6f08582fdab331
candidate=${1:-HEAD}
out=$(mktemp -d "${TMPDIR:-/tmp}/plainsong-tab.XXXXXX")
echo "Results $out"
core=Packages/MarkdownCore/Sources/MarkdownCore
for arm in base candidate; do
    revision=$base
    if [[ "$arm" == candidate ]]; then revision=$candidate; fi
    mkdir "$out/$arm"
    git -C "$repo" archive "$revision" "$core" | tar -x -C "$out/$arm"
    dir="$out/$arm/$core"
    sources=("$dir"/{MarkdownCore,MarkdownEditTypes,UTF16Ranges,MarkdownTextEditingSupport,MarkdownFenceScanner,MarkdownFenceScanner+Lines,MathEditing,MathInsertionContext,FormattingEditing,AutoPairing,CheckboxEditing,CodeFenceEditing,ListEditing,MarkdownLinkSelection,TableEditing,MarkdownTableRowStructure}.swift)
    swiftc -O -whole-module-optimization -module-cache-path "$out/modules" "${sources[@]}" "$here/Probe.swift" -o "$out/$arm/probe"
done
printf 'round\tarm\trows\tshape\tsample\telapsed_ns\n' > "$out/samples.tsv"
round=0
for arm in base candidate candidate base candidate base base candidate; do
    round=$((round + 1))
    "$out/$arm/probe" | awk -v round="$round" -v arm="$arm" 'BEGIN{FS=OFS="\t"}{print round,arm,$0; n++} END{exit n!=50}' >> "$out/samples.tsv"
done
