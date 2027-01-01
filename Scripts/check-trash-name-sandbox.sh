#!/bin/bash
# Compile the production WorkspaceKit Trash path into a signed app-sandbox process, hand it a
# workspace folder through LaunchServices (the folder grant the Open panel gives), and require
# a file and a folder to reach the real ~/.Trash under their own names with no staging left.
#
# Manual check, not part of `make test`: it puts two small probe items in the user's Trash,
# which the sandboxed probe cannot remove again. Empty the Trash afterwards to delete them.
set -euo pipefail
repository="$(cd "$(dirname "$0")/.." && pwd)"
package="$repository/Packages/WorkspaceKit"
swift build --package-path "$package"
build_path="$(swift build --package-path "$package" --show-bin-path)"
work="$(mktemp -d "${TMPDIR:-/tmp}/plainsong-trash-name-probe.XXXXXX")"
bundle="$work/PlainsongTrashNameProbe.app"
bundle_id="app.plainsong.trash-name-probe"
cleanup() {
    pkill -f "$bundle/Contents/MacOS/" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT
mkdir -p "$bundle/Contents/MacOS"
objects=()
for module in WorkspaceKit WorkspaceCore MarkdownCore SourceTextBuffers Yams CYaml; do
    if [[ -f "$build_path/$module.o" ]]; then
        objects+=("$build_path/$module.o")
    else
        module_build="$build_path/$module.build"
        [[ -d "$module_build" ]] || { echo "Missing build directory for $module" >&2; exit 1; }
        count_before=${#objects[@]}
        while IFS= read -r -d '' object; do
            objects+=("$object")
        done < <(/usr/bin/find "$module_build" -type f -name '*.o' -print0)
        [[ ${#objects[@]} -gt $count_before ]] || { echo "Missing built objects for $module" >&2; exit 1; }
    fi
done
swiftc -parse-as-library -I "$build_path" -I "$build_path/Modules" \
    -I "$repository/Packages/MarkdownCore/Sources/SourceTextBuffers/include" \
    -I "$package/.build/checkouts/Yams/Sources/CYaml/include" \
    "$repository/Scripts/trash-name-sandbox-probe/TrashNameSandboxProbe.swift" \
    "${objects[@]}" -o "$bundle/Contents/MacOS/PlainsongTrashNameProbe"
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$bundle_id</string>
<key>CFBundleExecutable</key><string>PlainsongTrashNameProbe</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSUIElement</key><true/>
<key>CFBundleDocumentTypes</key><array><dict>
<key>CFBundleTypeRole</key><string>Editor</string>
<key>LSHandlerRank</key><string>None</string>
<key>LSItemContentTypes</key><array><string>public.folder</string></array>
</dict></array>
</dict></plist>
PLIST
codesign --force --sign - --entitlements "$repository/App/Plainsong.entitlements" "$bundle"
codesign -d --entitlements :- "$bundle" 2>/dev/null | grep -q com.apple.security.app-sandbox

# The workspace lives outside the probe's container, so the LaunchServices grant is its only
# access. Unique names keep the probe items apart from anything already in the Trash.
suffix="$(uuidgen | cut -c1-8 | tr '[:upper:]' '[:lower:]')"
file_name="plainsong-trash-name-probe-$suffix.md"
folder_name="plainsong-trash-name-probe-$suffix-folder"
workspace="$work/workspace"
mkdir -p "$workspace/notes/$folder_name"
printf '# Trash me\n' > "$workspace/notes/$file_name"
printf '# Inside\n' > "$workspace/notes/$folder_name/inside.md"
printf '%s\n%s\n' "$file_name" "$folder_name" > "$workspace/probe-names.txt"
output="$work/probe.out"
open -W -n -g -a "$bundle" --stdout "$output" --stderr "$output" "$workspace" &
open_pid=$!
for _ in $(seq 1 90); do
    kill -0 "$open_pid" 2>/dev/null || break
    sleep 1
done
if kill -0 "$open_pid" 2>/dev/null; then
    kill "$open_pid" 2>/dev/null || true
    cat "$output" 2>/dev/null || true
    echo "FAIL: the sandbox probe did not finish within 90 seconds" >&2
    exit 1
fi
wait "$open_pid" || true
cat "$output"
grep -q '^PASS:' "$output" || { echo "FAIL: the sandbox probe did not pass" >&2; exit 1; }

for name in "$file_name" "$folder_name"; do
    [[ ! -e "$workspace/notes/$name" ]] || { echo "FAIL: $name is still in the workspace" >&2; exit 1; }
done
leftovers="$(/usr/bin/find "$workspace" -maxdepth 1 -name '.plainsong-trash-*' -print)"
[[ -z "$leftovers" ]] || { echo "FAIL: staging left in the workspace: $leftovers" >&2; exit 1; }
echo "PASS: sandboxed Trash keeps item names ($file_name, $folder_name are in the Trash)"
