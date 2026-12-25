#!/usr/bin/env bash
# The hands and eyes of integration_test/device_walk_test.dart: reads the
# test's output, presses the keys it asks for and takes the screenshots.
#
# Usage: flutter test ... | tool/device_check/watch.sh android|linux|ios <out dir>
set -uo pipefail
WHERE="$1"; OUT="$2"
mkdir -p "$OUT"
while IFS= read -r line; do
  echo "$(date +%T) ${line:0:400}"
  case "$line" in
    # The tool does not always exit by itself after a failed test on a device.
    *"walk [E]"* | *DAWN_DONE*) (sleep 20; pkill -f "flutter_tools.*test integration_test") & ;;
    *DAWN_SHOT:*)
      file="$OUT/${line##*DAWN_SHOT:}.png"
      if [ "$WHERE" = android ]; then
        adb exec-out screencap -p < /dev/null > "$file"
      elif [ "$WHERE" = ios ]; then
        xcrun simctl io "$DAWN_SIMULATOR" screenshot "$file" < /dev/null 2> /dev/null
        touch "${file%.png}.done"
      else
        import -window root "$file" < /dev/null
      fi ;;
    *DAWN_KEY:*)
      adb shell input keyevent "KEYCODE_${line##*DAWN_KEY:}" < /dev/null ;;
  esac
done
