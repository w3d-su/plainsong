#!/bin/bash
# run-typing.sh <work folder> <workload> <rounds>
#
# Types the same keys into both builds in turn: before after after before, repeated.
# The work folder must hold before.app and after.app (Release builds, signed under their own bundle identifier),
# typing-driver.dylib and what make-fixture.py writes.
# Results: <work folder>/out/<workload>-<launch>-<build>.txt.
# It stops at the first failure and when <work folder>/out/STOP exists. It never starts beside a running Plainsong.
work=$(cd "$1" && pwd) || exit 1; workload=$2; rounds=$3; folder=$work/folder
case $workload in
  sweep)  mode=sweep  count=2;;   # bursts of three keys, pauses of 1.3 to 2.0 s
  aimed)  mode=aimed  count=4;;   # the same, pauses of 1.35 to 1.41 s, when the folder read ends
  folder) mode=pause  count=5;;   # bursts of six keys, pauses of 2.6 s
  steady) mode=steady count=65;;  # one key every 150 ms, no pause
  *) echo "unknown workload $workload"; exit 1;;
esac
mkdir -p "$work/out" "$work/home"
launch=$(find "$work/out" -name "$workload-*.txt" | wc -l | tr -d ' ')

type_once() {
  local app=$work/$1.app out=$work/out/$workload-$launch-$1.txt file=$folder/pause-check.md
  pgrep -x Plainsong > /dev/null && { echo "a Plainsong is already running"; return 1; }
  cp "$work/post.md" "$file"
  trap 'pkill -9 -f "$work/(before|after).app/Contents/MacOS/Plainsong"' EXIT
  open -n -g -a "$app" --env DYLD_INSERT_LIBRARIES="$work/typing-driver.dylib" --env CFFIXED_USER_HOME="$work/home" \
    --env DRIVE_OUT="$out" --env DRIVE_FILE="$file" --env DRIVE_FOLDER="$folder" --env DRIVE_MODE=$mode --env DRIVE_COUNT=$count \
    --env DRIVE_DELAY=9 --env DRIVE_PARAGRAPH=每天早上 \
    --args -SUEnableAutomaticChecks NO -ApplePersistenceIgnoreState YES -NSAppSleepDisabled YES
  for _ in $(seq 1 120); do
    sleep 1
    grep -q DONE "$out" 2> /dev/null && { echo "$(basename "$out") $(grep -oE 'load [0-9.]+' "$out")"; return 0; }
  done
  echo "failed: $(basename "$out")"; tail -3 "$out"; return 1
}

for _ in $(seq 1 "$rounds"); do
  for build in before after after before; do
    [ -e "$work/out/STOP" ] && { echo "stopped"; exit 0; }
    # Wait up to a minute for other work on this Mac to calm down.
    for _ in $(seq 1 12); do [ "$(sysctl -n vm.loadavg | awk '{print int($2)}')" -lt 26 ] && break; sleep 5; done
    launch=$((launch + 1)); type_once $build || exit 1
    sleep 1
  done
done
