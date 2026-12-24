#!/usr/bin/env bash
# The hands and eyes of integration_test/device_walk_test.dart: reads its marker
# lines from logcat, presses the keys it asks for and takes the screenshots.
#
# Usage: tool/device_check/watch.sh <out dir>
set -uo pipefail
OUT="$1"
mkdir -p "$OUT"
adb logcat -c || true
adb logcat -v raw -s flutter | while IFS= read -r line; do
  case "$line" in
    DAWN_SHOT:*) adb exec-out screencap -p < /dev/null > "$OUT/${line#DAWN_SHOT:}.png"; echo "$line" ;;
    DAWN_KEY:*)  adb shell input keyevent "KEYCODE_${line#DAWN_KEY:}" < /dev/null; echo "$line" ;;
    DAWN_*)      echo "$line" ;;
    *"Exception"*|*"overflowed"*) echo "app: ${line:0:300}" ;;
  esac
  [ "$line" = "DAWN_DONE" ] && break
done
