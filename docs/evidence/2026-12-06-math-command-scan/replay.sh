#!/bin/bash
set -euo pipefail
evidence=$(cd "$(dirname "$0")" && pwd)
repo=$(git -C "$evidence" rev-parse --show-toplevel)
base=c7190300d5956f7668ce1a39a5798f2045f3da47
core=Packages/MarkdownCore/Sources/MarkdownCore
case "${1:-synthetic}" in
    synthetic) probe="$evidence/main.swift" ;;
    corpus) probe="$evidence/corpus/main.swift" ;;
    *) echo "Usage: bash replay.sh [synthetic|corpus]" >&2; exit 2 ;;
esac
out=$(mktemp -d "${TMPDIR:-/tmp}/plainsong-math-replay.XXXXXX")
echo "Results $out"
cd "$out"
git -C "$repo" archive "$base" "$core" | tar -x
sed '/^public enum MarkdownFormattingCommand/,$d' "$core/MarkdownEditTypes.swift" > MarkdownEditResult.swift
for arm in base candidate; do
    mkdir "$arm"
    if [[ "$arm" == candidate ]]; then
        git -C "$repo" cat-file blob 3374e3ebeba06dfee39d575e80ac2aa70b3aa4a7 > "$core/MathEditing.swift"
        git -C "$repo" cat-file blob 36a44a8cf9b8c310a43fd411056c3fbc5ff32ef0 > "$core/MathInsertionContext.swift"
    fi
    swiftc -O -whole-module-optimization -module-cache-path "$out/modules" MarkdownEditResult.swift \
        "$core"/{MarkdownCore,MarkdownTextEditingSupport,MarkdownFenceScanner,MarkdownFenceScanner+Lines,MathEditing,MathInsertionContext}.swift \
        "$probe" -o "$arm/probe"
done
rounds=(1-base 2-final 3-final 4-base 5-final 6-base 7-base 8-final)
if [[ "${1:-synthetic}" == corpus ]]; then
    git -C "$repo" archive "$base" Fixtures | tar -x
    printf 'round\tarm\tfile\tposition\tcommand\tsample\tresult\telapsed_ns\n' > samples.tsv
    for run in "${rounds[@]}"; do
        arm=${run#*-}
        program=base/probe
        if [[ "$arm" == final ]]; then program=candidate/probe; fi
        "$program" Fixtures > "$run.tsv"
        cut -f1-5 "$run.tsv" > "$run.outcomes"
        cmp 1-base.outcomes "$run.outcomes"
        awk -v round="${run%-*}" -v arm="$arm" 'BEGIN{FS=OFS="\t"} NF==6{print round,arm,$0;n++} END{exit n!=96}' \
            "$run.tsv" >> samples.tsv
    done
    exit 0
fi
for arm in base candidate; do
    for mode in verify padding edge; do "$arm/probe" "$mode" > "$arm/$mode.txt"; done
done
cmp base/verify.txt candidate/verify.txt
cmp base/padding.txt candidate/padding.txt
cmp "$evidence/before-edge.txt" base/edge.txt
cmp "$evidence/after-edge.txt" candidate/edge.txt
shasum -a 256 -c "$evidence/expected.sha256"
printf 'round\tarm\tfixture\trepetitions\tsample\telapsed_ns\n' > samples.tsv
for run in "${rounds[@]}"; do
    arm=${run#*-}
    program=base/probe
    if [[ "$arm" == final ]]; then program=candidate/probe; fi
    "$program" 1 64 512 8192 > "$run.tsv"
    awk -v round="${run%-*}" -v arm="$arm" 'BEGIN {FS=OFS="\t"} NF==4 {print round,arm,$1,$2,$3,$4;rows++} END {exit rows!=108}' \
        "$run.tsv" >> samples.tsv
done
python3 "$evidence/summarize.py" samples.tsv
