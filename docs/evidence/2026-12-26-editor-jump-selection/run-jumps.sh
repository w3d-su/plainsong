#!/bin/bash
# run-jumps.sh <work folder> <find|focus|sidebar> <rounds> [name ...]
#
# Starts <name>.app of every name, main and branch by default, side by side and lets jump-probe.dylib work them.
# Nothing is timed. Side by side matters: with one copy at a time, updates that read the old selection late are rarer.
# The work folder must hold the apps (Release builds signed under their own bundle identifier), jump-probe.dylib and post.md.
# Results: <work folder>/jumps/<mode>-<round>-<build>.txt. Only these copies are ever stopped.
work=$(cd "$1" && pwd) || exit 1; mode=$2; rounds=$3; shift 3; builds=(${@:-main branch})
locked() { ioreg -n Root -d1 -a | grep -A1 CGSSessionScreenIsLocked | grep -q true; }
trap 'pkill -9 -f "$work/($(IFS="|"; echo "${builds[*]}")).app/Contents/MacOS/Plainsong"' EXIT
mkdir -p "$work/jumps"; round=$(find "$work/jumps" -name "$mode-*-${builds[0]}.txt" | wc -l | tr -d ' ')
for _ in $(seq 1 "$rounds"); do
  locked && { echo "the screen is locked"; exit 2; }
  round=$((round + 1))
  for build in "${builds[@]}"; do
    home=$work/home-$build; place=$work/place-$build; out=$work/jumps/$mode-$round-$build.txt
    rm -rf "$home" "$place"; mkdir -p "$home" "$place"; cp "$work/post.md" "$place/a.md"
    env=(--env DYLD_INSERT_LIBRARIES="$work/jump-probe.dylib" --env CFFIXED_USER_HOME="$home" --env JUMP_OUT="$out" --env JUMP_MODE="$mode")
    open=("$place/a.md")
    if [ "$mode" = sidebar ]; then (echo "另一篇文章"; echo; cat "$work/post.md") > "$place/b.md"; env+=(--env JUMP_FOLDER="$place"); open=(); fi
    open -n -g -a "$work/$build.app" "${env[@]}" "${open[@]}" --args -SUEnableAutomaticChecks NO -ApplePersistenceIgnoreState YES -NSAppSleepDisabled YES
  done
  for _ in $(seq 1 60); do sleep 0.5; [ "$(grep -lE '^(DONE|FAILED)' "$work"/jumps/$mode-$round-*.txt 2> /dev/null | wc -l)" -eq ${#builds[@]} ] && break; done
  for build in "${builds[@]}"; do echo "$mode $round $build: $(tail -1 "$work/jumps/$mode-$round-$build.txt" | cut -c1-200)"; done
  pkill -9 -f "$work/($(IFS="|"; echo "${builds[*]}")).app/Contents/MacOS/Plainsong"; sleep 0.5
done
