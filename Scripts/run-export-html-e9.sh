#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Match the other serialized Xcode and simulator lanes, even with a per-app TMPDIR.
lock_path="${PLAINSONG_XCODEBUILD_LOCK:-/private/tmp/plainsong-xcodebuild-test.lock}"
mkdir -p "$(dirname "$lock_path")"
if [ "${1:-}" != "--locked" ]; then
    deadline=$((SECONDS + 300))
    while true; do
        set +e
        lockf -k -t 0 "$lock_path" /bin/bash -c '
            "$@"; child_result=$?
            if [ "$child_result" = 1 ]; then exit 2; fi
            exit "$child_result"
        ' e9-child "$PWD/Scripts/run-export-html-e9.sh" --locked "$@"
        result=$?
        set -e
        case "$result" in
            0|65) exit "$result" ;;
            1|75) ;;
            *) exit "$result" ;;
        esac
        if [ "$SECONDS" -ge "$deadline" ]; then
            echo "still pending; quiet-machine admission timeout" >&2
            exit 75
        fi
        sleep 30
    done
fi
shift
smoke=0
mode=export
if [ "${1:-}" = "--smoke" ]; then smoke=1; shift; fi
case "${1:-}" in --plain) mode=plain; shift ;; --typing) mode=typing; shift ;; --build-only) mode=build; shift ;; esac
configuration="${1:-Debug}"
case "$configuration" in Debug|Release) ;; *) echo "Usage: $0 [--smoke] [--plain|--typing|--build-only] Debug|Release" >&2; exit 2 ;; esac
stamp="$(date +%Y%m%d-%H%M%S)-$$"
evidence_root="${PLAINSONG_E9_EVIDENCE_ROOT:-/private/tmp/plainsong-export-f-e9}/$configuration-$mode-$stamp"
mkdir -p "$evidence_root"
set +e
/usr/bin/python3 - "$evidence_root/start.json" "$smoke" "$configuration" <<'CHECK'
import hashlib,json,math,os,subprocess,sys
limit=float(os.environ.get('PLAINSONG_MAX_LOAD','6'))
if not math.isfinite(limit) or limit<=0: raise SystemExit('Invalid PLAINSONG_MAX_LOAD')
builds={}
for name in ('xcodebuild','swift-build','swift-frontend','clang','ld'):
    result=subprocess.run(['pgrep','-x',name],capture_output=True,text=True)
    if result.returncode not in (0,1): raise SystemExit(result.stderr)
    if result.returncode==0: builds[name]=result.stdout.splitlines()
data={'load':list(os.getloadavg()),'max_load':limit,'top_cpu':subprocess.check_output(['ps','-Ao','%cpu,comm','-r'],text=True).splitlines()[:6],'build_processes':builds,'product_sha':subprocess.check_output(['git','rev-parse','HEAD'],text=True).strip(),'smoke':sys.argv[2]=='1','configuration':sys.argv[3],'release_testability_override':sys.argv[3]=='Release','scheme':'PerformanceTests'}
# A custom build root may be reused across checkouts. A marker from an older
# probe must not certify a different workload or a locally edited app.
paths = ["App", "Packages", "PerformanceTests", "Fixtures", "project.yml", "Package.resolved",
         "Scripts/performance-required-resources.txt", "Scripts/run-export-html-e9.sh", "Scripts/verify-export-typing.py"]
digest = hashlib.sha256(data["product_sha"].encode())
digest.update(subprocess.check_output(["git", "diff", "--binary", "HEAD", "--", *paths]))
for path in subprocess.check_output(["git", "ls-files", "-z", "--others", "--exclude-standard", "--", *paths]).split(b"\0"):
    if path:
        digest.update(path + b"\0")
        with open(path, "rb") as source:
            digest.update(hashlib.sha256(source.read()).digest())
data["build_input"] = digest.hexdigest()
with open(sys.argv[1],'w') as stream: json.dump(data,stream,indent=2)
print(f"Export E9 quiet check: load {data['load'][0]:.2f}; ceiling {limit}; builds={builds}; evidence={os.path.dirname(sys.argv[1])}",flush=True)
# Smoke remains correctness-only and bypasses load, but never concurrent builds.
sys.exit(75 if builds or (sys.argv[2]!='1' and data['load'][0]>limit) else 0)
CHECK
admission=$?
set -e
if [ "$admission" != 0 ]; then
    echo "still pending; no performance samples recorded" >&2
    exit "$admission"
fi
product_sha="$(git rev-parse HEAD)"
build_root="${PLAINSONG_E9_BUILD_ROOT:-/private/tmp/plainsong-e9-build-$product_sha}"
derived_data="$build_root/$configuration"
mkdir -p "$derived_data"
# macOS Bash 3.2 treats an empty array as unset under set -u.
# Debug already enables testability; making it explicit preserves its behavior.
test_settings=(ENABLE_TESTABILITY=YES)
build_marker="$derived_data/build-complete-PerformanceTests"
build_input="$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["build_input"])' "$evidence_root/start.json")"
app="$derived_data/Build/Products/$configuration/Plainsong.app/Contents"
if [ ! -f "$build_marker" ] || [ "$(cat "$build_marker")" != "$build_input" ] ||
    [ ! -x "$app/MacOS/PlainsongPDFRenderer" ] || [ ! -x "$app/PlugIns/PerformanceTests.xctest/Contents/MacOS/PerformanceTests" ]; then
    rm -f "$build_marker"
    make generate
    set +e
    xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration "$configuration" -onlyUsePackageVersionsFromResolvedFile \
        -destination 'platform=macOS' -parallel-testing-enabled NO -derivedDataPath "$derived_data" \
        "${test_settings[@]}" build-for-testing > "$evidence_root/build.log" 2>&1
    build_result=$?
    set -e
    /usr/bin/python3 - "$evidence_root/end.json" "$build_result" <<'BUILD_END'
import json,os,subprocess,sys
with open(sys.argv[1],'w') as stream:
    json.dump({'load':list(os.getloadavg()),'top_cpu':subprocess.check_output(['ps','-Ao','%cpu,comm','-r'],text=True).splitlines()[:6],'exit_code':int(sys.argv[2])},stream,indent=2)
BUILD_END
    if [ "$build_result" != 0 ]; then exit "$build_result"; fi
    printf '%s\n' "$build_input" > "$build_marker"
    # Compilation changes load: re-enter through the same quiet checks before measuring.
    if [ "$mode" != build ]; then
        options=(--locked)
        if [ "$smoke" = 1 ]; then options+=(--smoke); fi
        if [ "$mode" = plain ]; then options+=(--plain); fi
        if [ "$mode" = typing ]; then options+=(--typing); fi
        exec "$PWD/Scripts/run-export-html-e9.sh" "${options[@]}" "$configuration"
    fi
fi
if [ "$mode" = build ]; then
    if [ ! -f "$evidence_root/end.json" ]; then
        /usr/bin/python3 - "$evidence_root/end.json" <<'CACHE_END'
import json,os,subprocess,sys
with open(sys.argv[1],'w') as stream:
    json.dump({'load':list(os.getloadavg()),'top_cpu':subprocess.check_output(['ps','-Ao','%cpu,comm','-r'],text=True).splitlines()[:6],'exit_code':0,'reused_build':True},stream,indent=2)
CACHE_END
    fi
    echo "Build evidence: $evidence_root"
    exit 0
fi
filters=(-only-testing:PerformanceTests/ExportHTMLPerformanceTests -only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testTypingDuringActiveHTMLExportStaysWithinTheExistingFrameBudget)
if [ "$mode" = plain ]; then
    filters=(-only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testTypingWithoutHTMLExportForRecordedLoadComparison)
fi
# --typing checks same-document cancellation and second-document isolation
# for HTML and PDF, each with 16 paired rounds by default. See
# docs/decisions/2026-12-20-export-render-and-typing.md.
typing=0
typing_rounds="${PLAINSONG_E9_TYPING_ROUNDS:-16}"
if [ "$mode" = typing ]; then
    typing=1
    filters=(-only-testing:PerformanceTests/AppBackedEditorPerformanceTests/testTypingStaysIsolatedFromActiveHTMLAndPDFExport)
fi
set +e
TEST_RUNNER_PLAINSONG_EXPORT_E9_SMOKE="$smoke" TEST_RUNNER_PLAINSONG_RUN_EXPORT_E9=1 \
    TEST_RUNNER_PLAINSONG_RUN_EXPORT_E9_TYPING="$typing" \
    TEST_RUNNER_PLAINSONG_E9_TYPING_ROUNDS="$typing_rounds" \
    xcodebuild -project Plainsong.xcodeproj -scheme PerformanceTests -configuration "$configuration" -onlyUsePackageVersionsFromResolvedFile \
    -destination 'platform=macOS' -parallel-testing-enabled NO -derivedDataPath "$derived_data" \
    -resultBundlePath "$evidence_root/Results.xcresult" "${test_settings[@]}" test-without-building "${filters[@]}" \
    > "$evidence_root/run.log" 2> "$evidence_root/run.stderr.log"
result=$?
if [ "$mode" = typing ] && [ "$result" = 0 ]; then
    # A skipped, stale or partial probe must not leave a green receipt.
    /usr/bin/python3 Scripts/verify-export-typing.py "$evidence_root/run.log" "$configuration" \
        "$smoke" "$typing_rounds" || result=65
fi
set -e
/usr/bin/python3 - "$evidence_root/end.json" "$result" <<'RECORD'
import json,os,subprocess,sys
with open(sys.argv[1],'w') as stream:
    json.dump({'load':list(os.getloadavg()),'top_cpu':subprocess.check_output(['ps','-Ao','%cpu,comm','-r'],text=True).splitlines()[:6],'exit_code':int(sys.argv[2])},stream,indent=2)
RECORD
printf 'Evidence: %s\n' "$evidence_root"
exit "$result"
