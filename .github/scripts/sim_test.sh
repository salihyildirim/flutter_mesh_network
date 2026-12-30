#!/usr/bin/env bash
# The smoke test on the booted simulator $SIM, in the current folder. Once
# the app is up, Flutter gives itself five seconds to connect to it, and a
# busy runner now and then needs longer. Only that is tried again; any other
# failure fails at once.
set -uo pipefail

for attempt in 1 2 3; do
  flutter test integration_test/platform_smoke_test.dart -d "$SIM" 2>&1 | tee sim_test.log && exit 0
  grep -q 'Connecting to the VM Service timed out' sim_test.log || exit 1
done
exit 1
