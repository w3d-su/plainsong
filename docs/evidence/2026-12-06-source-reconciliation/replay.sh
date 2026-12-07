#!/bin/sh
set -eu
evidence=$(CDPATH= cd -- "$(dirname "$0")" && pwd)
repo=$(git -C "$evidence" rev-parse --show-toplevel)
pin=2c421fec9564edc4613262b1402351709e638080
core=Packages/MarkdownCore/Sources
file="$core/MarkdownCore/ExactSourceReconciliation.swift"
work=$(mktemp -d "${TMPDIR:-/tmp}/plainsong-reconcile-replay.XXXXXX")
printf 'Replay directory %s\n' "$work"
cd "$work"
git -C "$repo" archive -o "$work/input.tar" "$pin" "$file" "$core/MarkdownCore/ExactSourceText.swift" "$core/SourceTextBuffers"
for arm in base candidate; do
    mkdir "$arm"
    tar -xf input.tar -C "$arm"
    expected=9dccfe2be6b8d171ec53abae734432dde6fdcd16
    if [ "$arm" = candidate ]; then
        expected=f73b4997aa057ebdbd01419e914b8327937e1da5
        if git -C "$repo" cat-file -e "$expected^{blob}" 2>/dev/null; then
            git -C "$repo" cat-file blob "$expected" > "$arm/$file"
        else
            cp "$repo/$file" "$arm/$file"
        fi
    fi
    test "$(git hash-object "$arm/$file")" = "$expected"
done
xcrun clang -O2 -I "base/$core/SourceTextBuffers/include" -c "base/$core/SourceTextBuffers/SourceTextBuffers.c" -o buffers.o
python3 -B "$evidence/triples.py" > triples.tsv
for arm in base candidate; do
    swiftc -O -whole-module-optimization -module-cache-path "$work/modules" -I "$arm/$core/SourceTextBuffers/include" \
        "$arm/$core/MarkdownCore/ExactSourceText.swift" "$arm/$file" "$evidence/probe.swift" buffers.o -o "$arm-probe"
    "./$arm-probe" audit > "$arm-audit.tsv"
    "./$arm-probe" triples < triples.tsv
    "./$arm-probe" budget > "$arm-budget.tsv"
done
cmp base-audit.tsv candidate-audit.tsv
cmp base-budget.tsv candidate-budget.tsv
python3 -B "$evidence/oracle.py"
shasum -a 256 -c "$evidence/oracle.sha256"
for round in 1-base 2-candidate 3-candidate 4-base 5-candidate 6-base 7-base 8-candidate; do
    "./${round#*-}-probe" > "measured-$round.tsv"
done
python3 -B "$evidence/summarize.py"
