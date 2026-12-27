#!/usr/bin/env bash
# Runs the walk through the app.
#
# Usage: tool/device_check/run.sh phone|tv|laptop android|linux|ios <out dir>
#
# On Android it uses the emulator that is already booted. On Linux it needs a
# display, and shows what the emulators cannot: the video picture. On iOS it
# uses the booted simulator whose id is in DAWN_SIMULATOR.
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
  adb shell settings put secure immersive_mode_confirmations confirmed
  adb shell svc power stayon true
  adb shell input keyevent KEYCODE_WAKEUP
  # The image's own launcher is often "not responding" for a while, and that
  # message would take the remote's key presses.
  adb shell settings put global hide_error_dialogs 1
  # Booted is not ready: an app started while the system is still busy can wait
  # behind its splash screen for ever.
  for _ in $(seq 24); do
    load="$(adb shell cat /proc/loadavg < /dev/null | cut -d. -f1)"
    echo "Device load $load"
    [ "${load:-9}" -lt 3 ] && break
    sleep 10
  done
  adb shell am broadcast -a android.intent.action.CLOSE_SYSTEM_DIALOGS > /dev/null
  # A television never leaves "remote" mode; this image starts in touch mode,
  # and Android swallows the first arrow that ends it. Not before now: a busy
  # system loses it.
  if [ "$SHAPE" = tv ]; then
    adb shell input keyevent KEYCODE_DPAD_UP; sleep 2
    adb shell input keyevent KEYCODE_DPAD_DOWN; sleep 2
  fi
  # Flutter finds a freshly started app through logcat, and right after boot
  # the app's line can be lost among everything else.
  adb logcat -G 16M; adb logcat -c
  (adb logcat -v time > /tmp/logcat.txt 2>&1 &)
elif [ "$WHERE" = ios ]; then
  DEVICE="$DAWN_SIMULATOR"
  SERVER=http://127.0.0.1:8082
else
  DEVICE=linux
  SERVER=http://127.0.0.1:8082
fi

walk() {
  # Gives up on a run whose app never reports in, so it can be tried again.
  (
    sleep "$([ "$WHERE" = android ] && echo 240 || echo 480)"
    [ -e "$OUT/01-first-run.png" ] && exit
    echo "The app did not report in; what the device says:"
    if [ "$WHERE" = ios ]; then
      xcrun simctl io "$DEVICE" screenshot "$OUT/00-not-started.png" 2> /dev/null
    fi
    if [ "$WHERE" = android ]; then
      adb exec-out screencap -p > "$OUT/00-not-started.png"
      pid="$(adb shell pidof com.dawnplayer.player)"
      grep -E "\( *${pid:-none}\)|ANR in|am_anr|Process .* has died|FATAL" /tmp/logcat.txt | tail -90
      adb shell dumpsys window | grep -E "mCurrentFocus|mFocusedApp"
    fi
    pkill -f "flutter_tools.*test integration_test"
  ) &
  local guard=$!
  # Not its exit code: that is 0 for some ways of being stopped.
  timeout 1080 flutter test integration_test/device_walk_test.dart -d "$DEVICE" \
    --reporter expanded \
    --dart-define=DAWN_CHECK_SERVER="$SERVER" \
    --dart-define=DAWN_SW_DECODE=true \
    --dart-define=DAWN_CLOUD_URL="${DAWN_CLOUD_URL:-}" \
    --dart-define=DAWN_SHOTS="$([ "$WHERE" = ios ] && echo "$OUT")" \
    --dart-define=DAWN_FORCE_TV="$([ "$SHAPE" = tv ] && echo true || echo false)" \
    2>&1 | tee /tmp/walk.log | "$HERE/watch.sh" "$WHERE" "$OUT"
  grep -q "DAWN_LOG:0 problems" /tmp/walk.log
  STATUS=$?
  # The walk turns on a subtitle that is made of pictures. Without a decoder
  # the player drops it again and only says so here.
  if grep -a "Could not find subtitle decoder" /tmp/walk.log; then
    echo "The Blu-ray subtitle cannot be shown"
    STATUS=1
  fi
  kill "$guard" 2> /dev/null
}

walk
if [ ! -e "$OUT/01-first-run.png" ]; then
  echo "Trying once more"
  walk
fi
"$HERE/pictures.sh" "$OUT"
exit "$STATUS"
