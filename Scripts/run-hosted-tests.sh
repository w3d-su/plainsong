#!/bin/bash
# Preserve the local combined test action; CI exposes bundle resources before execution.
# XCODE_TEST_TARGETS (space-separated bundle, class or method identifiers) runs only
# those selections so CI can split bundles across parallel jobs and local runs can
# focus one XCTest method. Unset keeps the scheme's full test set. Xcode still builds
# every bundle in the scheme: -only-testing only narrows execution.
# XCODE_SKIP_TESTS (space-separated bundles or Bundle/Class names) subtracts from that set.
# XCODE_TEST_PHASE lets CI build once and test on other machines: `build` stops after
# build-for-testing, and `test` runs the products already in XCODE_DERIVED_DATA, without
# the project. Unset does both here.
set -euo pipefail
cd "$(dirname "$0")/.."
# The package graph is the committed Package.resolved (Scripts/generate-project.sh):
# a build that would resolve anything else fails here instead of in a release.
args=(-project Plainsong.xcodeproj -scheme Plainsong -configuration Debug -onlyUsePackageVersionsFromResolvedFile)
if [ -n "${XCODE_DERIVED_DATA:-}" ]; then
    args+=(-derivedDataPath "$XCODE_DERIVED_DATA")
fi
python3="${PLAINSONG_PYTHON3:-/usr/bin/python3}"
phase="${XCODE_TEST_PHASE:-}"
case "$phase" in
""|build|test)
    ;;
*)
    echo "error: XCODE_TEST_PHASE must be empty, build, or test: $phase" >&2
    exit 2
    ;;
esac
if [ -n "$phase" ]; then
    : "${XCODE_ARTIFACT_DIR:?XCODE_TEST_PHASE requires an evidence directory}"
    : "${XCODE_DERIVED_DATA:?XCODE_TEST_PHASE requires isolated DerivedData}"
fi
if [ "$phase" = build ]; then
    args+=(COMPILER_INDEX_STORE_ENABLE=NO)
fi
if [ "$phase" = test ]; then
    xctestruns=("$XCODE_DERIVED_DATA"/Build/Products/*.xctestrun)
    if [ "${#xctestruns[@]}" -ne 1 ] || [ ! -f "${xctestruns[0]}" ]; then
        echo "Expected one .xctestrun in $XCODE_DERIVED_DATA/Build/Products, found: ${xctestruns[*]}" >&2
        exit 1
    fi
    args=(-xctestrun "${xctestruns[0]}" -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$XCODE_DERIVED_DATA")
fi
test_args=()
runs_performance_tests=true
if [ -n "${XCODE_TEST_TARGETS:-}" ]; then
    runs_performance_tests=false
    for target in $XCODE_TEST_TARGETS; do
        test_args+=("-only-testing:$target")
        case "$target" in
        PerformanceTests|PerformanceTests/?*)
            runs_performance_tests=true
            ;;
        esac
    done
fi
for target in ${XCODE_SKIP_TESTS:-}; do
    test_args+=("-skip-testing:$target")
done
run_xcode() {
    local log_name="$1"
    shift
    if [ -n "${XCODE_ARTIFACT_DIR:-}" ]; then
        mkdir -p "$XCODE_ARTIFACT_DIR"
        xcodebuild "${args[@]}" "$@" 2>&1 | tee "$XCODE_ARTIFACT_DIR/$log_name.log"
    else
        xcodebuild "${args[@]}" "$@"
    fi
}

if ! command -v xcodebuild >/dev/null 2>&1; then
    echo "error: xcodebuild is required to run hosted tests" >&2
    exit 127
fi

is_ci=false
for marker in "${CI:-}" "${GITHUB_ACTIONS:-}" "${TEST_RUNNER_CI:-}" "${TEST_RUNNER_GITHUB_ACTIONS:-}"; do
    if [ "$marker" = true ]; then
        is_ci=true
        break
    fi
done

# A fully qualified class or method, or one of the two bundles that cannot contain
# the recorder-dependent AppTests, can exclude the recorder. Other bundle
# selections, unknown forms, CI, and unset selections remain conservative.
selection_excludes_export_recorder() {
    [ "$is_ci" = false ] || return 1
    [ -n "${XCODE_TEST_TARGETS:-}" ] || return 1
    saw_target=false
    for target in $XCODE_TEST_TARGETS; do
        saw_target=true
        case "$target" in
        PerformanceTests|PlainsongUITests)
            continue
            ;;
        esac
        if [[ ! "$target" =~ ^(PlainsongTests|PerformanceTests|PlainsongUITests)/[A-Za-z_][A-Za-z0-9_]*(/[A-Za-z_][A-Za-z0-9_]*)?$ ]]; then
            return 1
        fi
        case "$target" in
        PlainsongTests/ExportHTMLOfflineTests|PlainsongTests/ExportHTMLOfflineTests/*|\
        PlainsongTests/ExportPDFOfflineTests|PlainsongTests/ExportPDFOfflineTests/*)
            return 1
            ;;
        esac
    done
    [ "$saw_target" = true ]
}

need_export_recorder=true
if selection_excludes_export_recorder; then
    need_export_recorder=false
fi

# ExportHTMLOfflineTests and ExportPDFOfflineTests read the loopback request
# recorder's port and skip without it. Keep the recorder for every broad or
# uncertain run, and let focused non-offline selections avoid its startup cost.
if [ "$phase" != build ] && [ "$need_export_recorder" = true ] && [ -z "${TEST_RUNNER_PLAINSONG_EXPORT_TEST_PROXY_PORT:-}" ]; then
    if [ ! -x "$python3" ]; then
        echo "error: Python 3 is required to start the hosted export recorder: $python3" >&2
        exit 127
    fi
    proxy_tmp="${PLAINSONG_EXPORT_PROXY_TMPDIR:-${TMPDIR:-/private/tmp}}"
    proxy_root="$(mktemp -d "$proxy_tmp/plainsong-export-f-proxy.XXXXXX")"
    "$python3" Scripts/export_html_network_proxy.py --port-file "$proxy_root/port" > "$proxy_root/proxy.log" 2>&1 &
    proxy_pid=$!
    trap 'kill "$proxy_pid" 2>/dev/null || true; rm -rf "$proxy_root"' EXIT
    for _ in {1..100}; do
        if [ -s "$proxy_root/port" ]; then break; fi
        sleep 0.05
    done
    if [ ! -s "$proxy_root/port" ]; then cat "$proxy_root/proxy.log" >&2; exit 1; fi
    TEST_RUNNER_PLAINSONG_EXPORT_TEST_PROXY_PORT="$(cat "$proxy_root/port")"
    export TEST_RUNNER_PLAINSONG_EXPORT_TEST_PROXY_PORT
fi
test_action=test
if [ -n "${XCODE_ARTIFACT_DIR:-}" ]; then
    : "${XCODE_DERIVED_DATA:?CI preflight requires isolated DerivedData}"
    if [ "$phase" != test ]; then
        run_xcode build-for-testing build-for-testing
    fi
    if [ "$phase" = build ]; then
        exit 0
    fi
    if [ "$runs_performance_tests" = true ]; then
        if [ ! -x "$python3" ]; then
            echo "error: Python 3 is required for PerformanceTests resource preflight: $python3" >&2
            exit 127
        fi
        bundle="$XCODE_DERIVED_DATA/Build/Products/Debug/Plainsong.app/Contents/PlugIns/PerformanceTests.xctest"
        "$python3" Scripts/preflight-performance-resources.py \
            "$bundle" "$XCODE_ARTIFACT_DIR/performance-resources.json" \
            2>&1 | tee "$XCODE_ARTIFACT_DIR/preflight.log"
    fi
    test_action=test-without-building
fi
test_args+=("$test_action")
if [ -n "${XCODE_RESULT_BUNDLE:-}" ]; then
    mkdir -p "$(dirname "$XCODE_RESULT_BUNDLE")"
    run_xcode test -resultBundlePath "$XCODE_RESULT_BUNDLE" "${test_args[@]}"
else
    run_xcode test "${test_args[@]}"
fi
