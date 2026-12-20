#!/bin/bash
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../../.." && pwd)"
root="$(mktemp -d /private/tmp/editor-ablation.XXXXXX)"
echo "Writing builds and observations to $root"
cp "$here"/{ReviewTyping.swift,analyze.py,build.sh,link-tests.sh,locked.py,measure.py,quiet.py,deferred.py,trace.sh,switches.py,budgets.sh,start.py} "$root/"
cd "$root"
base=da4722587d4c11384152bacc90b0cdc020ad752e
main=c8eda469a28c9f457c3e6eb58aaa18e139c6b727
(cd "$repo" && shasum -a 256 -c "$here/sources.sha256")
mkdir main before
git -C "$repo" archive "$main" | tar -xf - -C main
git -C "$repo" archive "$base" | tar -xf - -C before
for path in Packages/EditorKit/Sources/EditorKit/{EditorHighlightScheduler,EditorNativeSourceCache,MarkdownEditorView}.swift \
            Packages/MarkdownCore/Sources/MarkdownCore/HighlightScheduler.swift \
            PerformanceTests/AppBackedEditorPerformanceTests+HighlightScheduling.swift; do
    cp "$repo/$path" "before/$path"
done
cp -R before ab
cp -R before candidate
apply=Packages/EditorKit/Sources/EditorKit/MarkdownTextView+HighlightApply.swift
cmp "$repo/$apply" "main/$apply"
cp "$repo/$apply" "candidate/$apply"
python3 switches.py
export NODE_SOURCE="$repo/preview-src/node_modules"
if [[ -n "${CACHED_PACKAGES:-}" ]]; then cp -cR "$CACHED_PACKAGES" SourcePackages; fi
python3 locked.py bash build.sh main ab
python3 locked.py python3 start.py factorial 90
python3 locked.py python3 measure.py style
python3 locked.py python3 measure.py repeat
python3 locked.py bash build.sh before candidate
python3 locked.py python3 start.py verify 150
python3 locked.py bash budgets.sh main candidate
for name in factorial style repeat verify; do python3 analyze.py "$name.tsv"; done
python3 locked.py bash trace.sh
python3 locked.py python3 measure.py pair
python3 analyze.py pair.tsv --actions
