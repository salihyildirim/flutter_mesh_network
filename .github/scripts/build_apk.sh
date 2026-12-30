#!/usr/bin/env bash
# flutter build apk --debug in the current folder, patient with the network:
# Maven Central now and then answers 429 to a runner for minutes on end, and
# the Gradle Plugin Portal has moments in which it does not find an artifact
# it serves. Only that is tried again; any other failure fails at once. The
# output is kept in build.log.
set -uo pipefail

# Flutter's own words for a download that failed, or Gradle listing the URL
# at which it looked for an artifact in vain.
network='downloading artifacts from the network|^ +- https://[^ ]+\.(pom|module|jar|aar)$'

for wait in 60 120 180 240 0; do
  flutter build apk --debug 2>&1 | tee build.log && exit 0
  grep -Eq "$network" build.log || exit 1
  [ "$wait" = 0 ] && exit 1
  sleep "$wait"
done
