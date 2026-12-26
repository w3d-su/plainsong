#!/bin/bash
# run-both.sh <work folder> <workload> <rounds>
#
# Types the same keys into both builds at once and in turns, 15 keys each in the order main branch branch main, and in the
# next pair of launches the other way round. So both builds meet the same state of the Mac, and pairs differ less from each
# other than with run-typing.sh. One round is two pairs. The workloads are plain, swept, closed and closed175 of
# run-typing.sh, and the work folder holds what it needs. Results: <work folder>/out-both/<workload>-<launch>-<build>.txt.
# It stops at the first failure and when <work folder>/out-both/STOP exists. It never starts beside a running Plainsong.
work=$(cd "$1" && pwd) || exit 1; workload=$2; rounds=$3
gap=150; find=()
case $workload in
  plain) ;;
  swept) gap=153;;
  closed) find=(--env DRIVE_FIND=寫作);;
  closed175) gap=175; find=(--env DRIVE_FIND=寫作);;
  *) echo "unknown workload $workload"; exit 1;;
esac
out=$work/out-both; mkdir -p "$out"
launch=$(find "$out" -name "$workload-*.txt" | wc -l | tr -d ' ')

calm() { [ "$(sysctl -n vm.loadavg | awk '{print int($2)}')" -lt 26 ]; }

start() { # <build> <turn> <launch>
  mkdir -p "$work/home-$1" "$work/lone-$1"; cp "$work/post.md" "$work/lone-$1/find-check.md"
  open -n -g -a "$work/$1.app" --env DYLD_INSERT_LIBRARIES="$work/typing-driver.dylib" --env CFFIXED_USER_HOME="$work/home-$1" \
    --env DRIVE_OUT="$out/$workload-$3-$1.txt" --env DRIVE_FILE="$work/lone-$1/find-check.md" --env DRIVE_COUNT=120 \
    --env DRIVE_GAP=$gap --env DRIVE_BLOCK=15 --env DRIVE_TURN=$2 --env DRIVE_START=$begin --env DRIVE_DELAY=4 \
    --env DRIVE_PARAGRAPH=每天早上 "${find[@]}" "$work/lone-$1/find-check.md" --args -SUEnableAutomaticChecks NO \
    -ApplePersistenceIgnoreState YES -NSAppSleepDisabled YES
}

type_both() { # <build that begins> <the other>
  pgrep -x Plainsong > /dev/null && { echo "a Plainsong is already running"; return 1; }
  trap 'pkill -9 -f "$work/(main|branch).app/Contents/MacOS/Plainsong"' EXIT
  begin=$(($(date +%s) + 16)); start "$1" 0 $((launch + 1)); start "$2" 1 $((launch + 2)); launch=$((launch + 2))
  for _ in $(seq 1 100); do
    sleep 1
    [ "$(cat "$out/$workload-$((launch - 1))-$1.txt" "$out/$workload-$launch-$2.txt" 2> /dev/null | grep -c '^DONE')" = 2 ] &&
      { echo "$workload $((launch - 1)) $1 and $launch $2, $(grep -oE 'load [0-9.]+' "$out/$workload-$launch-$2.txt")"; return 0; }
  done
  echo "failed: $workload $((launch - 1)) and $launch"; tail -n 3 "$out/$workload-$((launch - 1))-$1.txt" "$out/$workload-$launch-$2.txt"; return 1
}

for _ in $(seq 1 "$rounds"); do
  for order in "main branch" "branch main"; do
    [ -e "$out/STOP" ] && { echo "stopped"; exit 0; }
    # Wait up to ten minutes for other work on this Mac to calm down. analyze.py leaves out what began at a higher load.
    for _ in $(seq 1 120); do calm && break; [ -e "$out/STOP" ] && break; sleep 5; done
    calm || { echo "not calm after ten minutes, or stopped"; exit 1; }
    type_both $order || exit 1
    sleep 1
  done
done
