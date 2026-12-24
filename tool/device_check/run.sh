#!/usr/bin/env bash
# Runs the walk through the app.
#
# Usage: tool/device_check/run.sh phone|tv|laptop android|linux <out dir>
#
# On Android it uses the emulator that is already booted. On Linux it needs a
# display, and shows what the emulators cannot: the video picture.
set -uo pipefail
SHAPE="$1"; WHERE="$2"; OUT="$3"
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "$WHERE" = android ]; then
  DEVICE=emulator-5554
  SERVER=http://10.0.2.2:8082
  if [ "$SHAPE" = tv ]; then
    # A television as an app sees it: 1080p at 960x540 logical pixels.
    adb shell wm size 1920x1080
    adb shell wm density 320
  fi
  adb shell settings put global hide_error_dialogs 1
  adb shell settings put secure immersive_mode_confirmations confirmed
  adb shell svc power stayon true
  adb shell input keyevent KEYCODE_WAKEUP
else
  DEVICE=linux
  SERVER=http://127.0.0.1:8082
fi
timeout 1080 flutter test integration_test/device_walk_test.dart -d "$DEVICE" \
  --reporter expanded \
  --dart-define=DAWN_CHECK_SERVER="$SERVER" \
  --dart-define=DAWN_SW_DECODE=true \
  --dart-define=DAWN_FORCE_TV="$([ "$SHAPE" = tv ] && echo true || echo false)" \
  2>&1 | "$HERE/watch.sh" "$WHERE" "$OUT"
STATUS=${PIPESTATUS[0]}
"$HERE/pictures.sh" "$OUT"
exit "$STATUS"
