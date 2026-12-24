#!/usr/bin/env bash
# Prints small copies of the screenshots into the log, so they can be looked at
# where the run's artifacts cannot be downloaded.
#
# Usage: tool/device_check/pictures.sh <out dir>
for f in "$1"/*.png; do
  [ -s "$f" ] || continue
  name="$(basename "$f" .png)"
  ffmpeg -loglevel error -y -i "$f" \
    -vf "scale='if(gt(iw,ih),960,-2)':'if(gt(iw,ih),-2,960)'" -q:v 6 "/tmp/$name.jpg" < /dev/null
  base64 -w 3000 "/tmp/$name.jpg" | sed "s|^|DAWN_IMG:$name:|"
done
exit 0
