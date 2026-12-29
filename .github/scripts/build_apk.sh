#!/usr/bin/env bash
# flutter build apk --debug in the current folder, patient with the network:
# Maven Central now and then answers 429 to a runner for minutes on end.
# Only that is tried again; any other failure fails at once. The output is
# kept in build.log.
set -uo pipefail

for wait in 60 120 180 240 0; do
  flutter build apk --debug 2>&1 | tee build.log && exit 0
  grep -q 'downloading artifacts from the network' build.log || exit 1
  [ "$wait" = 0 ] && exit 1
  sleep "$wait"
done
