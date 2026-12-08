#!/bin/bash
set -euo pipefail
evidence=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$evidence" rev-parse --show-toplevel)
base=c7190300d5956f7668ce1a39a5798f2045f3da47
candidate=${1:-HEAD}
out=$(mktemp -d "${TMPDIR:-/tmp}/plainsong-scalar.XXXXXX")
echo "Results $out"
core=Packages/MarkdownCore/Sources/MarkdownCore
for arm in base candidate; do
    revision=$base
    if [[ "$arm" == candidate ]]; then revision=$candidate; fi
    mkdir "$out/$arm"
    git -C "$repo" archive "$revision" "$core" | tar -x -C "$out/$arm"
    dir="$out/$arm/$core"
    sources=("$dir"/{MarkdownCore,MarkdownEditTypes,UTF16Ranges,MarkdownTextEditingSupport,MarkdownFenceScanner,MarkdownFenceScanner+Lines,MathEditing,MathInsertionContext,FormattingEditing,AutoPairing,CheckboxEditing,CodeFenceEditing,ListEditing,MarkdownLinkSelection,TableEditing,MarkdownTableRowStructure}.swift)
    for probe in Probe PublicProbe ResultAudit; do
        swiftc -O -whole-module-optimization -module-cache-path "$out/modules" "${sources[@]}" "$evidence/$probe.swift" -o "$out/$arm/$probe"
    done
    "$out/$arm/PublicProbe" > "$out/$arm-public.tsv"
    cmp "$out/$arm-public.tsv" "$evidence/$arm-public.tsv"
    "$out/$arm/ResultAudit" --edits > "$out/$arm-edits.tsv"
done
python3 "$evidence/check-results.py" "$out/base-edits.tsv" "$out/candidate-edits.tsv"
printf 'round\tarm\tbackend\tposition\tinput\tsample\telapsed_ns_per_128\n' > "$out/samples.tsv"
round=0
for arm in base candidate candidate base candidate base base candidate; do
    round=$((round+1))
    "$out/$arm/Probe" | awk -v round="$round" -v arm="$arm" 'BEGIN{FS=OFS="\t"}{print round,arm,$0;n++} END{exit n!=48}' >> "$out/samples.tsv"
done
