#!/usr/bin/env bash
# The smoke test on the booted simulator $SIM, in the current folder.
#
# Flutter learns where the app's VM service is from the simulator's log, and
# starts reading the log as it launches the app. The first reader in a newly
# booted simulator needs seconds to attach and misses the line; Flutter then
# waits twelve minutes for it and gives up. Measured on Flutter 3.27: the
# app was up and idle, a plain app started after it passed. Hence the reader
# that is started and thrown away here.
#
# Once it has the address, Flutter allows five seconds to connect, which a
# busy runner now and then exceeds. After either of the two the test is run
# once more; any other failure fails at once.
set -uo pipefail

echo "log reader warm-up: $(xcrun simctl spawn "$SIM" log stream --timeout 5 2>&1 | wc -l) lines"

for attempt in 1 2; do
  flutter test integration_test/platform_smoke_test.dart -d "$SIM" 2>&1 | tee sim_test.log && exit 0
  grep -q 'Connecting to the VM Service timed out' sim_test.log && continue
  grep -q 'loading .*platform_smoke_test' sim_test.log &&
    grep -q 'Test timed out after 12 minutes' sim_test.log && continue
  exit 1
done
exit 1
