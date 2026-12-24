#!/usr/bin/env bash
# Runs the device walk on the emulator that is already booted.
#
# Usage: tool/device_check/run.sh phone|tv <out dir>
set -uo pipefail
SHAPE="$1"; OUT="$2"
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "$SHAPE" = tv ]; then
  # A television as an app sees it: 1080p at 960x540 logical pixels.
  adb shell wm size 1920x1080
  adb shell wm density 320
fi
adb shell settings put global window_animation_scale 0
adb shell settings put secure immersive_mode_confirmations confirmed
adb shell svc power stayon true
adb shell input keyevent KEYCODE_WAKEUP
"$HERE/watch.sh" "$OUT" &
WATCH=$!
timeout 900 flutter test integration_test/device_walk_test.dart -d emulator-5554 \
  --reporter expanded \
  --dart-define=DAWN_SW_DECODE=true \
  --dart-define=DAWN_FORCE_TV="$([ "$SHAPE" = tv ] && echo true || echo false)"
STATUS=$?
kill "$WATCH" 2>/dev/null; pkill -f "adb logcat" 2>/dev/null
adb exec-out screencap -p > "$OUT/zz-last.png"
adb logcat -d -t 400 | grep -E "flutter|AndroidRuntime|DEBUG|ActivityTaskManager" | tail -60
# Small copies in the log, so the pictures can be read without the artifact.
for f in "$OUT"/*.png; do
  [ -s "$f" ] || continue
  name="$(basename "$f" .png)"
  ffmpeg -loglevel error -y -i "$f" -vf "scale='if(gt(iw,ih),960,-2)':'if(gt(iw,ih),-2,960)'" -q:v 6 "/tmp/$name.jpg"
  base64 -w 3000 "/tmp/$name.jpg" | sed "s|^|DAWN_IMG:$name:|"
done
exit $STATUS
