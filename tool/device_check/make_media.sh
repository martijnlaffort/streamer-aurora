#!/usr/bin/env bash
# Test media for the device check, generated from ffmpeg's own test patterns so
# nothing has to be downloaded and nobody else owns any of it.
#
#   film.mkv   MKV: two audio languages, two text subtitles, one picture (PGS)
#              subtitle. MKV on purpose: it is what most libraries hold and what
#              a Chromecast refuses.
#   live/      A short HLS stream, played as a live channel.
#
# Usage: tool/device_check/make_media.sh <out dir>
set -euo pipefail
OUT="$1"
HERE="$(cd "$(dirname "$0")" && pwd)"
SECONDS_LONG=240
mkdir -p "$OUT/live"

srt() { # <language word>
  local n=1 t
  for ((t = 1; t < SECONDS_LONG - 5; t += 5)); do
    printf '%d\n%s,000 --> %s,600\n%s subtitle %d\n\n' "$n" \
      "$(date -u -d "@$t" +%T)" "$(date -u -d "@$((t + 4))" +%T)" "$1" "$n"
    n=$((n + 1))
  done
}
srt English > "$OUT/en.srt"
srt Nederlandse > "$OUT/nl.srt"
python3 "$HERE/make_pgs.py" "$OUT/pictures.sup" "$SECONDS_LONG"

# The Dutch tracks carry "dut", the code Matroska itself uses: a viewer who
# asked for "nl" has to get them.
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=1280x720:rate=25:duration=$SECONDS_LONG" \
  -f lavfi -i "sine=frequency=440:duration=$SECONDS_LONG" \
  -f lavfi -i "sine=frequency=660:duration=$SECONDS_LONG" \
  -i "$OUT/en.srt" -i "$OUT/nl.srt" -i "$OUT/pictures.sup" \
  -map 0:v -map 1:a -map 2:a -map 3:s -map 4:s -map 5:s \
  -c:v libx264 -preset ultrafast -crf 30 -g 50 -pix_fmt yuv420p -c:a aac -b:a 64k \
  -c:s:0 srt -c:s:1 srt -c:s:2 copy \
  -metadata:s:a:0 language=eng -metadata:s:a:1 language=dut \
  -metadata:s:s:0 language=eng -metadata:s:s:1 language=dut \
  -metadata:s:s:2 language=fre \
  -disposition:s:0 0 -disposition:s:1 0 -disposition:s:2 0 \
  "$OUT/film.mkv"

ffmpeg -hide_banner -loglevel error -y -t 60 -i "$OUT/film.mkv" \
  -map 0:v -map 0:a:0 -c copy -f hls -hls_time 4 -hls_list_size 0 \
  -hls_segment_filename "$OUT/live/seg_%03d.ts" "$OUT/live/index.m3u8"
ls -la "$OUT"
