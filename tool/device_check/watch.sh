#!/usr/bin/env bash
# The hands and eyes of integration_test/device_walk_test.dart: reads its marker
# lines from logcat, presses the keys it asks for and takes the screenshots.
#
# Usage: tool/device_check/watch.sh <out dir>
set -uo pipefail
OUT="$1"
mkdir -p "$OUT"

act() {
  local line
  while IFS= read -r line; do
    case "$line" in
      DAWN_SHOT:*) adb exec-out screencap -p < /dev/null > "$OUT/${line#DAWN_SHOT:}.png" ;;
      DAWN_KEY:*)  adb shell input keyevent "KEYCODE_${line#DAWN_KEY:}" < /dev/null ;;
      DAWN_*) ;;
      *"Exception"*|*"overflowed"*|*"Error"*) line="app: ${line:0:300}" ;;
      *) continue ;;
    esac
    echo "$(date +%T) $line"
  done
}

# Installing the app restarts adb now and then, which ends logcat. Only new
# lines after a restart, so nothing is pressed twice.
adb logcat -c 2> /dev/null
while :; do
  adb logcat -v raw -T 1 -s flutter 2> /dev/null | act
  sleep 1
done
