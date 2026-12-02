#!/bin/bash
set -euo pipefail
probe_dir="$(cd "$(dirname "$0")" && pwd)"
probe="${1:?usage: bash run.sh paste|save|autosave|save-memory|scan|native-copy baseline|updated}"
case "${2:?choose baseline or updated}" in
    baseline) flags=(-D BASELINE) ;;
    updated) flags=() ;;
    *) exit 2 ;;
esac
if [[ "$probe" == autosave ]]; then
    [[ "$2" == updated ]] || exit 2
    flags+=(-D PREPARED_AUTOSAVE)
    probe=save
fi
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
case "$probe" in
    native-copy)
        case "${3:-Debug}" in
            Debug) swift_opt=-Onone; c_opt=-O0 ;;
            Release) swift_opt=-O; c_opt=-O2 ;;
            *) exit 2 ;;
        esac
        c_source=Packages/MarkdownCore/Sources/SourceTextBuffers
        link=()
        if [[ -d "$c_source" ]]; then
            clang "$c_opt" -I "$c_source/include" -c "$c_source/SourceTextBuffers.c" -o "$scratch/buffers.o"
            link=(-I "$c_source/include" "$scratch/buffers.o")
        fi
        swiftc "$swift_opt" Packages/MarkdownCore/Sources/MarkdownCore/ExactSourceText.swift \
            "$probe_dir/native-copy.swift" ${link[@]+"${link[@]}"} -o "$scratch/probe"
        "$scratch/probe"
        ;;
    paste) swift ${flags[@]+"${flags[@]}"} "$probe_dir/paste.swift" ;;
    save|save-memory|scan)
        package="Packages/WorkspaceKit"
        swift build --package-path "$package"
        products="$(swift build --package-path "$package" --show-bin-path)"
        objects=()
        for module in WorkspaceKit WorkspaceCore MarkdownCore Yams CYaml SourceTextBuffers; do
            if [[ -f "$products/$module.o" ]]; then
                objects+=("$products/$module.o")
            elif [[ -d "$products/$module.build" ]]; then
                while IFS= read -r -d '' object; do objects+=("$object"); done \
                    < <(find "$products/$module.build" -name '*.o' -type f -print0)
            fi
        done
        swiftc ${flags[@]+"${flags[@]}"} -I "$products" -I "$products/Modules" \
            -I Packages/MarkdownCore/Sources/SourceTextBuffers/include \
            -I "$package/.build/checkouts/Yams/Sources/CYaml/include" \
            "$probe_dir/$probe.swift" "${objects[@]}" -o "$scratch/probe"
        if [[ "$probe" == save ]]; then mkdir "$scratch/fixture"; fi
        if [[ "$probe" == save-memory ]]; then
            /usr/bin/time -l "$scratch/probe" "$scratch/fixture.md"
            (cd "$scratch" && echo 'fae972222d455a2eaee1661ad9625502ec3bfc5ec38b87a6eec5afd5107331b5  fixture.md' | shasum -a 256 -c)
        else
            "$scratch/probe" "$scratch/fixture"
        fi
        ;;
    *) exit 2 ;;
esac
