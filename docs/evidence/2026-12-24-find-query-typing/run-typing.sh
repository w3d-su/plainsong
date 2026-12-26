#!/bin/bash
# run-typing.sh <work folder> <workload> <rounds>
#
# Types the same keys into both builds in turn: main branch branch main, repeated. The workloads:
#   plain   Find was never used. A key every 150 ms.
#   swept   The same with a key every 153 ms. 150 ms is 18 frames of a 120 Hz display, so all keys of one launch meet
#           the display at the same point of a frame. 153 ms spreads them over it.
#   closed  Find… was used and Escape closed its bar, so only the query is left. A key every 150 ms, before Find
#           counts again.
#   closed175  The same with a key every 175 ms, about when Find counts again.
#   open    The bar is still open. A key every 200 ms, so Find has often counted again before the next key.
#   between The bar is still open. A key every 175 ms, about when Find counts again.
#   fast    The bar is still open. A key every 100 ms, before Find counts again.
# The work folder must hold main.app and branch.app (build-release.sh), typing-driver.dylib and what make-fixture.py
# writes. Results: <work folder>/out/<workload>-<launch>-<build>.txt.
# It stops at the first failure and when <work folder>/out/STOP exists. It never starts beside a running Plainsong.
work=$(cd "$1" && pwd) || exit 1; workload=$2; rounds=$3
gap=150; find=()
case $workload in
  plain) ;;
  swept) gap=153;;
  closed) find=(--env DRIVE_FIND=寫作);;
  closed175) gap=175; find=(--env DRIVE_FIND=寫作);;
  open) gap=200; find=(--env DRIVE_FIND=寫作 --env DRIVE_BAR_OPEN=1);;
  between) gap=175; find=(--env DRIVE_FIND=寫作 --env DRIVE_BAR_OPEN=1);;
  fast) gap=100; find=(--env DRIVE_FIND=寫作 --env DRIVE_BAR_OPEN=1);;
  *) echo "unknown workload $workload"; exit 1;;
esac
mkdir -p "$work/out" "$work/home" "$work/lone"
launch=$(find "$work/out" -name "$workload-*.txt" | wc -l | tr -d ' ')

calm() { [ "$(sysctl -n vm.loadavg | awk '{print int($2)}')" -lt 26 ]; }

type_once() {
  local app=$work/$1.app out=$work/out/$workload-$launch-$1.txt file=$work/lone/find-check.md
  pgrep -x Plainsong > /dev/null && { echo "a Plainsong is already running"; return 1; }
  cp "$work/post.md" "$file"
  trap 'pkill -9 -f "$work/(main|branch).app/Contents/MacOS/Plainsong"' EXIT
  open -n -g -a "$app" --env DYLD_INSERT_LIBRARIES="$work/typing-driver.dylib" --env CFFIXED_USER_HOME="$work/home" \
    --env DRIVE_OUT="$out" --env DRIVE_FILE="$file" --env DRIVE_COUNT=65 --env DRIVE_GAP=$gap --env DRIVE_DELAY=4 \
    --env DRIVE_PARAGRAPH=每天早上 "${find[@]}" "$file" --args -SUEnableAutomaticChecks NO \
    -ApplePersistenceIgnoreState YES -NSAppSleepDisabled YES
  for _ in $(seq 1 60); do
    sleep 1
    grep -q DONE "$out" 2> /dev/null && { echo "$(basename "$out") $(grep -oE 'load [0-9.]+' "$out")"; return 0; }
  done
  echo "failed: $(basename "$out")"; tail -3 "$out"; return 1
}

for _ in $(seq 1 "$rounds"); do
  for build in main branch branch main; do
    [ -e "$work/out/STOP" ] && { echo "stopped"; exit 0; }
    # Wait up to ten minutes for other work on this Mac to calm down. analyze.py leaves out what began at a higher load.
    for _ in $(seq 1 120); do calm && break; [ -e "$work/out/STOP" ] && break; sleep 5; done
    calm || { echo "not calm after ten minutes, or stopped"; exit 1; }
    launch=$((launch + 1)); type_once $build || exit 1
    sleep 1
  done
done
