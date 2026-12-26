#!/bin/bash
# run-typing.sh <work folder> <workload> <rounds>
#
# Types the same keys into both builds in turn: main branch branch main, repeated. The control workload
# compares main with itself instead: main, then main with its autosave postponed until after the run.
# The work folder must hold main.app and branch.app (Release builds, signed under their own bundle identifier),
# typing-driver.dylib, large.md (Fixtures/large-1mb.md) and what make-fixture.py writes.
# Results: <work folder>/out/<workload>-<launch>-<build>.txt.
# It stops at the first failure and when <work folder>/out/STOP exists. It never starts beside a running Plainsong.
work=$(cd "$1" && pwd) || exit 1; workload=$2; rounds=$3
query=; folder=$work/lone; delay=4; post=$work/post.md; paragraph=每天早上; other=branch
case $workload in
  file)   mode=pause  count=7;;                                                       # bursts of six keys, pauses with an autosave
  folder) mode=pause  count=5; delay=9;  folder=$work/folder;;                         # the same with a 200-post folder open
  search) mode=pause  count=5; delay=13; folder=$work/folder; query="title: 第 8";;    # and a search left behind that matches 11 posts
  zhuyin) mode=zhuyin count=4;;                                                       # pairs of phrases, then a pause
  steady) mode=steady count=65;;                                                      # one key every 150 ms, no pause
  large)  mode=pause  count=5; delay=6; post=$work/large.md; paragraph="This deterministic paragraph";;  # the bursts in a 1 MB document
  control) mode=pause count=7; other=postponed;;                                      # the bursts of "file", without the autosave
  *) echo "unknown workload $workload"; exit 1;;
esac
mkdir -p "$work/out" "$work/home" "$folder"
launch=$(find "$work/out" -name "$workload-*.txt" | wc -l | tr -d ' ')

type_once() {
  local app=$work/$1.app out=$work/out/$workload-$launch-$1.txt file=$folder/pause-check.md later=()
  [ "$1" = postponed ] && { app=$work/main.app; later=(-Plainsong.settings.autosaveIntervalSeconds '<real>30</real>'); }
  pgrep -x Plainsong > /dev/null && { echo "a Plainsong is already running"; return 1; }
  cp "$post" "$file"
  local env=(--env DYLD_INSERT_LIBRARIES="$work/typing-driver.dylib" --env CFFIXED_USER_HOME="$work/home" --env DRIVE_OUT="$out"
    --env DRIVE_FILE="$file" --env DRIVE_MODE=$mode --env DRIVE_COUNT=$count --env DRIVE_DELAY=$delay
    --env DRIVE_PARAGRAPH="$paragraph")
  local open=("$file")
  [ "$folder" = "$work/folder" ] && { env+=(--env DRIVE_FOLDER="$folder"); open=(); }
  [ -n "$query" ] && env+=(--env DRIVE_QUERY="$query")
  trap 'pkill -9 -f "$work/(main|branch).app/Contents/MacOS/Plainsong"' EXIT
  open -n -g -a "$app" "${env[@]}" "${open[@]}" --args -SUEnableAutomaticChecks NO -ApplePersistenceIgnoreState YES \
    -NSAppSleepDisabled YES "${later[@]}"
  for _ in $(seq 1 90); do
    sleep 1
    grep -q DONE "$out" 2> /dev/null && { echo "$(basename "$out") $(grep -oE 'load [0-9.]+' "$out")"; return 0; }
  done
  echo "failed: $(basename "$out")"; tail -3 "$out"; return 1
}

for _ in $(seq 1 "$rounds"); do
  for build in main $other $other main; do
    [ -e "$work/out/STOP" ] && { echo "stopped"; exit 0; }
    # Wait up to a minute for other work on this Mac to calm down.
    for _ in $(seq 1 12); do [ "$(sysctl -n vm.loadavg | awk '{print int($2)}')" -lt 26 ] && break; sleep 5; done
    launch=$((launch + 1)); type_once $build || exit 1
    sleep 1
  done
done
