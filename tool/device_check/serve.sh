#!/usr/bin/env bash
# Makes the test media and serves it, and a provider that lists it, in the
# background. Set MOCK_MEDIA_BASE to where the app reaches port 8083.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
command -v ffmpeg > /dev/null || sudo apt-get install -y -qq ffmpeg > /dev/null
"$HERE/make_media.sh" /tmp/media
# Not PHP's own server for the media: it cannot answer range requests, which
# every seek is.
(npx --yes http-server@14 /tmp/media -p 8083 -s > /tmp/media.log 2>&1 &)
(MOCK_LANGUAGES=1 MOCK_COUNT=240 MOCK_SCOUNT=30 MOCK_LCOUNT=12 \
  PHP_CLI_SERVER_WORKERS=4 \
  php -S 0.0.0.0:8082 "$HERE/../mock_xtream.php" > /tmp/mock.log 2>&1 &)
for _ in $(seq 30); do
  curl -sf -o /dev/null "http://127.0.0.1:8082/player_api.php?username=demo&password=demo" \
    && curl -sfI -o /dev/null http://127.0.0.1:8083/film.mkv && exit 0
  sleep 1
done
echo "The test servers did not start"; tail /tmp/media.log /tmp/mock.log; exit 1
