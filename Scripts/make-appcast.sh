#!/bin/bash
# Build the Sparkle appcast for one release (docs/auto-update-plan.md §3.4, U2).
#
# Runs Sparkle's generate_appcast over a feed directory that holds the previous
# appcast.xml, if there is one, and adds the given DMG to it. generate_appcast
# signs the DMG, and signs the feed itself when the app in the DMG sets
# SURequireSignedFeed. Earlier items stay in the feed without their DMGs.
#
# Refused: an app without a SUPublicEDKey, a build older than the feed's newest,
# and a key that is not the private half of the app's SUPublicEDKey (the new
# item's download must come out signed).
#
# The EdDSA private key is read from the SPARKLE_ED_PRIVATE_KEY environment
# variable and passed on standard input. It is never written to disk, put on a
# command line, or printed.
#
# Usage:
#   SPARKLE_ED_PRIVATE_KEY=... Scripts/make-appcast.sh \
#       --dmg build/release/Plainsong-0.9.0-300-unsigned.dmg \
#       --tag v0.9.0 --feed-dir build/appcast [--channel beta] \
#       [--release-notes notes.md] [--sparkle-bin <dir>]
#
#   Scripts/make-appcast.sh --self-test [--sparkle-bin <dir>]
#
# --sparkle-bin defaults to the Sparkle artifact that `make release` resolves.
# Delta updates are not generated: the release job has only the new DMG.
set -euo pipefail

REPOSITORY_URL="https://github.com/w3d-su/plainsong"
FEED_NAME="appcast.xml"
DEFAULT_SPARKLE_BIN="build/release/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin"

fail() {
    echo "error: $*" >&2
    exit 1
}

# Prints the feed's item versions, newest first as generate_appcast wrote them.
feed_versions() {
    python3 - "$1" << 'PY'
import sys
import xml.etree.ElementTree as ET

namespace = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
for item in ET.parse(sys.argv[1]).getroot().iter("item"):
    version = item.find(f"{namespace}version")
    if version is not None and version.text:
        print(version.text.strip())
PY
}

# Prints "<version>\t<channel>\t<enclosure url>\t<signed|unsigned>" for the item
# with that version. "signed" means the enclosure carries an EdDSA signature.
feed_item() {
    python3 - "$1" "$2" << 'PY'
import sys
import xml.etree.ElementTree as ET

namespace = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
for item in ET.parse(sys.argv[1]).getroot().iter("item"):
    version = item.find(f"{namespace}version")
    if version is None or (version.text or "").strip() != sys.argv[2]:
        continue
    channel = item.find(f"{namespace}channel")
    enclosure = item.find("enclosure")
    signature = enclosure.get(f"{namespace}edSignature", "") if enclosure is not None else ""
    print("\t".join([
        sys.argv[2],
        (channel.text or "").strip() if channel is not None else "",
        enclosure.get("url", "") if enclosure is not None else "",
        "signed" if signature.strip() else "unsigned",
    ]))
PY
}

# Returns success when no disk image belonging to root is attached, 1 when one
# is still attached, and 2 when the attachment list could not be inspected.
# Capture hdiutil's complete output before looking for a match. A grep -q at the
# end of a pipe can close its input early and make hdiutil appear to fail under
# pipefail even when the match was found.
check_no_attached_images() {
    local root="$1" root_name info line
    root_name="$(basename "$root")"
    if info="$(hdiutil info)"; then
        :
    else
        echo "error: could not inspect attached disk images" >&2
        return 2
    fi
    while IFS= read -r line; do
        if [[ "$line" == *"image-path"* && "$line" == *"$root_name"* ]]; then
            return 1
        fi
    done <<< "$info"
    return 0
}

# Detaches a disk image by its device, which works whether or not its volume is
# mounted. Falls back to the mount point when the device is unknown.
detach_dmg() {
    local device="$1" mount="$2" target
    target="${device:-$mount}"
    hdiutil detach -quiet "$target" 2> /dev/null \
        || hdiutil detach -quiet -force "$target" 2> /dev/null \
        || true
    rmdir "$mount" 2> /dev/null || true
}

# Prints "<CFBundleVersion>\t<signed|unsigned>\t<key|nokey>" for the app inside a
# DMG: its build, whether it sets SURequireSignedFeed, and whether it has a
# SUPublicEDKey.
dmg_app_info() {
    local dmg="$1" mount attached device="" attempt mounted=0 status=0
    mount="$(mktemp -d "${TMPDIR:-/tmp}/plainsong-appcast-mount.XXXXXX")"
    # hdiutil can return success with the image attached and its volume not
    # mounted (seen on a loaded machine). A mount point is on another device
    # than its parent directory, so check that, and attach again if it is not.
    for attempt in 1 2 3; do
        attached="$(hdiutil attach -nobrowse -readonly -mountpoint "$mount" "$dmg")" || attached=""
        device="$(awk '/^\/dev\// { print $1; exit }' <<< "$attached")"
        if [[ "$(stat -f %d "$mount")" != "$(stat -f %d "$mount/..")" ]]; then
            mounted=1
            break
        fi
        echo "note: $dmg did not mount (attempt $attempt)" >&2
        if [[ -n "$device" ]]; then
            hdiutil detach -quiet "$device" 2> /dev/null || hdiutil detach -quiet -force "$device" 2> /dev/null || true
        fi
        device=""
        sleep 1
    done
    if [[ "$mounted" != 1 ]]; then
        rmdir "$mount" 2> /dev/null || true
        echo "error: could not mount $dmg" >&2
        return 1
    fi
    python3 - "$mount" << 'PY' || status=$?
import glob
import plistlib
import sys

apps = glob.glob(f"{sys.argv[1]}/*.app/Contents/Info.plist")
if len(apps) != 1:
    print(f"error: expected one app in the disk image, found {len(apps)}", file=sys.stderr)
    sys.exit(1)
with open(apps[0], "rb") as handle:
    info = plistlib.load(handle)
signed = info.get("SURequireSignedFeed")
signed = signed is True or (isinstance(signed, str) and signed.strip().lower() in {"yes", "true", "1"})
public_key = info.get("SUPublicEDKey")
has_key = isinstance(public_key, str) and public_key.strip() != ""
print("\t".join([
    str(info.get("CFBundleVersion", "")),
    "signed" if signed else "unsigned",
    "key" if has_key else "nokey",
]))
PY
    detach_dmg "$device" "$mount"
    return "$status"
}

make_appcast() {
    local dmg="" tag="" feed_dir="" channel="" notes="" sparkle_bin="$DEFAULT_SPARKLE_BIN"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dmg) dmg="$2"; shift 2 ;;
            --tag) tag="$2"; shift 2 ;;
            --feed-dir) feed_dir="$2"; shift 2 ;;
            --channel) channel="$2"; shift 2 ;;
            --release-notes) notes="$2"; shift 2 ;;
            --sparkle-bin) sparkle_bin="$2"; shift 2 ;;
            *) fail "unknown argument: $1" ;;
        esac
    done
    [[ -n "$dmg" && -n "$tag" && -n "$feed_dir" ]] || fail "--dmg, --tag and --feed-dir are required"
    [[ -f "$dmg" ]] || fail "no disk image at $dmg"
    [[ "$tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z]+([.-][0-9A-Za-z]+)*)?$ ]] \
        || fail "tag must look like vX.Y.Z or vX.Y.Z-<prerelease>: $tag"
    [[ -z "$channel" || "$channel" =~ ^[A-Za-z0-9._-]+$ ]] || fail "invalid channel: $channel"
    [[ -n "${SPARKLE_ED_PRIVATE_KEY:-}" ]] || fail "SPARKLE_ED_PRIVATE_KEY is not set"
    local generate_appcast="$sparkle_bin/generate_appcast" sign_update="$sparkle_bin/sign_update"
    [[ -x "$generate_appcast" && -x "$sign_update" ]] || fail "Sparkle tools not found in $sparkle_bin"

    local info version feed_signing app_key
    info="$(dmg_app_info "$dmg")"
    version="$(cut -f1 <<< "$info")"
    feed_signing="$(cut -f2 <<< "$info")"
    app_key="$(cut -f3 <<< "$info")"
    [[ "$version" =~ ^[0-9]+$ ]] || fail "the app's CFBundleVersion is not a number: '$version'"
    # An app without a public key cannot verify any update, so a feed for it
    # would offer a download that every copy of the app refuses.
    [[ "$app_key" == "key" ]] || fail "the app in $dmg has no SUPublicEDKey: updates are not set up in this build"

    mkdir -p "$feed_dir"
    local feed="$feed_dir/$FEED_NAME" previous_versions=""
    if [[ -f "$feed" ]]; then
        previous_versions="$(feed_versions "$feed")"
        # Sparkle never downgrades, so a release older than the feed's newest item
        # is a mistake (a re-run of an old tag), not an update.
        local newest
        newest="$(sort -n <<< "$previous_versions" | tail -1)"
        if [[ -n "$newest" && "$version" -lt "$newest" ]]; then
            fail "build $version is older than the feed's newest build $newest"
        fi
    fi

    local name
    name="$(basename "$dmg")"
    cp "$dmg" "$feed_dir/$name"
    local arguments=(
        --ed-key-file -
        --download-url-prefix "$REPOSITORY_URL/releases/download/$tag/"
        --link "$REPOSITORY_URL/releases/tag/$tag"
        --versions "$version"
        --maximum-deltas 0
        -o "$feed"
    )
    if [[ -n "$channel" ]]; then
        arguments+=(--channel "$channel")
    fi
    if [[ -n "$notes" ]]; then
        [[ -f "$notes" ]] || fail "no release notes at $notes"
        cp "$notes" "$feed_dir/${name%.dmg}.md"
        arguments+=(--embed-release-notes)
    fi

    echo "==> generate_appcast: build $version, tag $tag, channel ${channel:-default}, feed $feed_signing"
    printf '%s' "$SPARKLE_ED_PRIVATE_KEY" | "$generate_appcast" "${arguments[@]}" "$feed_dir"

    # The feed directory is what gets published: keep only the feed in it.
    rm -f "$feed_dir/$name" "$feed_dir/${name%.dmg}.md"
    rm -rf "$feed_dir/old_updates"

    echo "==> Verify the feed"
    [[ -f "$feed" ]] || fail "generate_appcast wrote no $FEED_NAME"
    local item expected_url
    item="$(feed_item "$feed" "$version")"
    expected_url="$REPOSITORY_URL/releases/download/$tag/$name"
    [[ -n "$item" ]] || fail "the feed has no item for build $version"
    [[ "$(cut -f3 <<< "$item")" == "$expected_url" ]] || fail "the item's download URL is not $expected_url"
    [[ "$(cut -f2 <<< "$item")" == "$channel" ]] || fail "the item's channel is not '${channel}'"
    # generate_appcast signs the download only when SPARKLE_ED_PRIVATE_KEY is the
    # private half of the app's SUPublicEDKey. With another key it prints a
    # warning, writes the item unsigned and exits 0, and the app then refuses the
    # update. The feed's own signature cannot show this: it is made and checked
    # with the same private key.
    [[ "$(cut -f4 <<< "$item")" == "signed" ]] \
        || fail "the download for build $version is not signed: SPARKLE_ED_PRIVATE_KEY does not match the app's SUPublicEDKey"
    local earlier
    for earlier in $previous_versions; do
        grep -qx "$earlier" <<< "$(feed_versions "$feed")" || echo "note: build $earlier left the feed (generate_appcast keeps the newest items)"
    done
    if [[ "$feed_signing" == "signed" ]]; then
        printf '%s' "$SPARKLE_ED_PRIVATE_KEY" | "$sign_update" --verify --ed-key-file - "$feed" \
            || fail "the feed's signature does not verify"
        echo "    feed signature verified"
    else
        echo "    the app does not set SURequireSignedFeed, so the feed is not signed"
    fi
    echo "==> Done: $feed"
}

# Builds a disk image holding a minimal app: enough for generate_appcast, which
# reads the bundle's version, minimum system version and update keys.
self_test_dmg() {
    local root="$1" version="$2" public_key="$3" signed_feed="$4" output="$5"
    local stage="$root/stage-$version"
    mkdir -p "$stage/Plainsong.app/Contents/MacOS"
    cp /usr/bin/true "$stage/Plainsong.app/Contents/MacOS/Plainsong"
    python3 - "$stage/Plainsong.app/Contents/Info.plist" "$version" "$public_key" "$signed_feed" << 'PY'
import plistlib
import sys

path, version, public_key, signed_feed = sys.argv[1:5]
info = {
    "CFBundleIdentifier": "app.plainsong.editor.appcast-self-test",
    "CFBundleExecutable": "Plainsong",
    "CFBundleName": "Plainsong",
    "CFBundlePackageType": "APPL",
    "CFBundleVersion": version,
    "CFBundleShortVersionString": "0.0.0",
    "LSMinimumSystemVersion": "14.0",
    "SUPublicEDKey": public_key,
}
if signed_feed == "signed":
    info["SURequireSignedFeed"] = True
    info["SUVerifyUpdateBeforeExtraction"] = True
with open(path, "wb") as handle:
    plistlib.dump(info, handle)
PY
    codesign --force --sign - "$stage/Plainsong.app" 2> /dev/null
    hdiutil create -quiet -volname Plainsong -srcfolder "$stage" -ov -format UDZO "$output" 2> /dev/null
}

self_test() {
    local sparkle_bin="$DEFAULT_SPARKLE_BIN"
    if [[ "${1:-}" == "--sparkle-bin" ]]; then
        sparkle_bin="$2"
    fi
    [[ -x "$sparkle_bin/generate_appcast" ]] || fail "Sparkle tools not found in $sparkle_bin"

    local root key public_key other_public_key feed failed=0
    root="$(mktemp -d "${TMPDIR:-/tmp}/plainsong-appcast-test.XXXXXX")"
    # A throwaway key that exists only for this run. Sparkle's private key file
    # is the base64 of the 32-byte Ed25519 seed.
    # macOS's own /usr/bin/openssl (LibreSSL 3.3) has no Ed25519.
    openssl genpkey -algorithm ed25519 -out "$root/key.pem" 2> /dev/null \
        || fail "this openssl cannot make an Ed25519 key; put OpenSSL 3 first on PATH ($(command -v openssl): $(openssl version))"
    openssl genpkey -algorithm ed25519 -out "$root/other.pem" 2> /dev/null
    key="$(openssl pkey -in "$root/key.pem" -outform DER | tail -c 32 | base64)"
    public_key="$(openssl pkey -in "$root/key.pem" -pubout -outform DER | tail -c 32 | base64)"
    other_public_key="$(openssl pkey -in "$root/other.pem" -pubout -outform DER | tail -c 32 | base64)"
    feed="$root/feed/$FEED_NAME"

    detach_unmounted_fixture() {
        local device
        [[ "${1%/*}" == "$root" && "$1" == *.dmg && -f "$1" && ! -L "$1" ]] || return 1
        device="$(hdiutil info -plist | python3 -c '
import os, plistlib, sys

target = os.path.realpath(sys.argv[1])
images = plistlib.loads(sys.stdin.buffer.read())["images"]
matches = [image for image in images if image.get("image-path") and os.path.realpath(image["image-path"]) == target]
if len(matches) != 1:
    sys.exit(1)
entities = matches[0]["system-entities"]
if not entities or any(entity.get("mount-point") for entity in entities):
    sys.exit(1)
print(entities[0]["dev-entry"])
' "$1")" || return 1
        [[ "$device" =~ ^/dev/disk[0-9]+$ ]] && hdiutil detach -quiet "$device"
    }

    expect() {
        local name="$1" want="$2"
        shift 2
        local got attempt
        for attempt in 1 2; do
            if SPARKLE_ED_PRIVATE_KEY="$key" "$0" "$@" --sparkle-bin "$sparkle_bin" > "$root/$name.log" 2>&1; then
                got=pass
                break
            fi
            got=fail
            [[ "$1" == --dmg ]] && grep -Fxq "error: could not mount $2" "$root/$name.log" || break
            got=mount-error
            detach_unmounted_fixture "$2" || break
            echo "self-test: $name detached an unmounted fixture after attempt $attempt" >&2
        done
        if [[ "$got" != "$want" ]]; then
            echo "self-test: $name expected $want, got $got" >&2
            sed 's/^/    /' "$root/$name.log" >&2
            failed=1
        fi
    }
    # A refusal must be the one the case is about, not an earlier accident.
    expect_reason() {
        local name="$1" reason="$2"
        if ! grep -qF "$reason" "$root/$name.log"; then
            echo "self-test: $name was not refused for: $reason" >&2
            sed 's/^/    /' "$root/$name.log" >&2
            failed=1
        fi
    }

    self_test_dmg "$root" 300 "$public_key" signed "$root/Plainsong-0.0.0-300-unsigned.dmg"
    self_test_dmg "$root" 301 "$public_key" signed "$root/Plainsong-0.0.0-301-unsigned.dmg"
    self_test_dmg "$root" 299 "$public_key" signed "$root/Plainsong-0.0.0-299-unsigned.dmg"
    self_test_dmg "$root" 400 "$public_key" unsigned "$root/Plainsong-0.0.0-400-unsigned.dmg"
    self_test_dmg "$root" 500 "$other_public_key" signed "$root/Plainsong-0.0.0-500-unsigned.dmg"
    self_test_dmg "$root" 600 "" unsigned "$root/Plainsong-0.0.0-600-unsigned.dmg"
    printf '## Changes\n\n- A change.\n' > "$root/notes.md"

    expect first pass --dmg "$root/Plainsong-0.0.0-300-unsigned.dmg" --tag v0.0.0-beta.1 \
        --feed-dir "$root/feed" --channel beta --release-notes "$root/notes.md"
    expect second pass --dmg "$root/Plainsong-0.0.0-301-unsigned.dmg" --tag v0.0.1 --feed-dir "$root/feed"
    expect older fail --dmg "$root/Plainsong-0.0.0-299-unsigned.dmg" --tag v0.0.0-old --feed-dir "$root/feed"
    expect bad-tag fail --dmg "$root/Plainsong-0.0.0-301-unsigned.dmg" --tag 'v1 2' --feed-dir "$root/other"
    expect unsigned-feed pass --dmg "$root/Plainsong-0.0.0-400-unsigned.dmg" --tag v0.0.2 --feed-dir "$root/plain"
    # The key is not the private half of the app's SUPublicEDKey: generate_appcast
    # leaves the download unsigned and still exits 0.
    expect wrong-key fail --dmg "$root/Plainsong-0.0.0-500-unsigned.dmg" --tag v0.0.3 --feed-dir "$root/wrong"
    expect_reason wrong-key "does not match the app's SUPublicEDKey"
    expect no-key fail --dmg "$root/Plainsong-0.0.0-600-unsigned.dmg" --tag v0.0.4 --feed-dir "$root/nokey"
    expect_reason no-key "has no SUPublicEDKey"

    if [[ "$failed" == 0 ]]; then
        # Both items are in the feed, the first kept its channel and URL without
        # its disk image, and only the feed file is left to publish.
        [[ "$(feed_versions "$feed" | sort -n | tr '\n' ' ')" == "300 301 " ]] \
            || { echo "self-test: feed versions are not 300 and 301" >&2; failed=1; }
        [[ "$(feed_item "$feed" 300)" == $'300\tbeta\thttps://github.com/w3d-su/plainsong/releases/download/v0.0.0-beta.1/Plainsong-0.0.0-300-unsigned.dmg\tsigned' ]] \
            || { echo "self-test: build 300's item changed" >&2; failed=1; }
        [[ "$(feed_item "$feed" 301)" == $'301\t\thttps://github.com/w3d-su/plainsong/releases/download/v0.0.1/Plainsong-0.0.0-301-unsigned.dmg\tsigned' ]] \
            || { echo "self-test: build 301's item is wrong" >&2; failed=1; }
        grep -q 'A change' "$feed" || { echo "self-test: release notes are not embedded" >&2; failed=1; }
        [[ "$(ls "$root/feed")" == "$FEED_NAME" ]] \
            || { echo "self-test: the feed directory holds more than the feed" >&2; failed=1; }
        grep -q 'sparkle-signatures' "$root/plain/$FEED_NAME" \
            && { echo "self-test: a feed for an app without SURequireSignedFeed was signed" >&2; failed=1; }
        [[ "$(feed_item "$root/plain/$FEED_NAME" 400 | cut -f4)" == "signed" ]] \
            || { echo "self-test: build 400's download is not signed" >&2; failed=1; }
        # A changed feed must stop verifying.
        sed -i '' 's/<sparkle:version>301</<sparkle:version>302</' "$feed"
        if printf '%s' "$key" | "$sparkle_bin/sign_update" --verify --ed-key-file - "$feed" > /dev/null 2>&1; then
            echo "self-test: a tampered feed still verifies" >&2
            failed=1
        fi
        # The key must not reach any log.
        if grep -rqF "$key" "$root"/*.log; then
            echo "self-test: the private key was printed" >&2
            failed=1
        fi
    fi

    # No case, passing or refused, may leave a disk image attached.
    if check_no_attached_images "$root"; then
        :
    else
        attachment_status=$?
        if [[ "$attachment_status" == 1 ]]; then
            echo "self-test: a disk image is still attached" >&2
        else
            echo "self-test: could not verify that disk images were detached" >&2
        fi
        failed=1
    fi

    rm -rf "$root"
    if [[ "$failed" != 0 ]]; then
        exit 1
    fi
    echo "make-appcast self-test passed"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    if [[ "${1:-}" == "--self-test" ]]; then
        shift
        self_test "$@"
    else
        make_appcast "$@"
    fi
fi
