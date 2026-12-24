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
  # Flutter finds a freshly started app through logcat, and right after boot
  # the app's line can be lost among everything else.
  adb logcat -G 16M; adb logcat -c
  (adb logcat -v time > /tmp/logcat.txt 2>&1 &)
else
  DEVICE=linux
  SERVER=http://127.0.0.1:8082
fi

walk() {
  # Gives up on a run whose app never reports in, so it can be tried again.
  (
    sleep 300
    [ -e "$OUT/01-first-run.png" ] && exit
    echo "The app did not report in; what the device says:"
    if [ "$WHERE" = android ]; then
      adb exec-out screencap -p > "$OUT/00-not-started.png"
      grep -E "flutter|AndroidRuntime|DEBUG|libc|dawnplayer|VM service" /tmp/logcat.txt | tail -80
    fi
    pkill -f "flutter_tools.*test integration_test"
  ) &
  local guard=$!
  timeout 1080 flutter test integration_test/device_walk_test.dart -d "$DEVICE" \
    --reporter expanded \
    --dart-define=DAWN_CHECK_SERVER="$SERVER" \
    --dart-define=DAWN_SW_DECODE=true \
    --dart-define=DAWN_FORCE_TV="$([ "$SHAPE" = tv ] && echo true || echo false)" \
    2>&1 | "$HERE/watch.sh" "$WHERE" "$OUT"
  STATUS=${PIPESTATUS[0]}
  kill "$guard" 2> /dev/null
}

walk
if [ ! -e "$OUT/01-first-run.png" ]; then
  echo "Trying once more"
  walk
fi
"$HERE/pictures.sh" "$OUT"
exit "$STATUS"
