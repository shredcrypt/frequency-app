#!/bin/zsh
# run-check.sh "<flags>" "<name in log>" <max seconds> [extra grep]
# Runs one FrequencyTest check in the background and prints its log lines. While it runs, a watchdog
# stops the TEST app the moment it shows any window on a display (a check must never take the screen).
# Example: scripts/run-check.sh "--check-tab-drag" "check tab-drag" 170
ROOT=${0:A:h:h}
L=~/Library/Logs/FrequencyTest/app.log
T=$(date -u +%Y-%m-%dT%H:%M:%SZ)
mkdir -p $ROOT/build
[[ $ROOT/build/test-window-watchdog -nt $ROOT/scripts/test-window-watchdog.swift ]] || swiftc -O -o $ROOT/build/test-window-watchdog $ROOT/scripts/test-window-watchdog.swift 2>/dev/null
$ROOT/build/test-window-watchdog $(( $3 + 5 )) > $ROOT/build/test-window-watchdog.out 2>&1 & W=$!
open -g -n /Applications/FrequencyTest.app --args ${=1}
for i in $(seq 1 $3); do sleep 1; awk -v t="$T" '$1 >= t' $L | grep -q "$2: \(done\|finished\)" && break; kill -0 $W 2>/dev/null || break; done
awk -v t="$T" '$1 >= t' $L | grep "$2\|${4:-zzzz}" | cut -c1-400
sleep 1; kill $W 2>/dev/null; cat $ROOT/build/test-window-watchdog.out
pgrep -f "FrequencyTest.app/Contents/MacOS/FrequencyTest" >/dev/null && { echo "test app still running: stopping it"; pkill -f "FrequencyTest.app/Contents/MacOS/FrequencyTest"; }
true
