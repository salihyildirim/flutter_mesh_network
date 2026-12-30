#!/usr/bin/env bash
# The plugin on an iOS runtime: the app around integration_test/smoke_app.dart
# on the booted simulator $SIM, and the line it reports in.
#
# Not `flutter test -d <simulator>`: Flutter finds the app's VM service by
# reading the simulator's log from the moment it launches the app, and on a
# CI runner that reader now and then attaches too late. The test then never
# loads, whatever the Flutter version (measured: the app was up and idle,
# and had announced its VM service). Here the log is read afterwards.
#
# Expects to run in the app's folder.
set -euo pipefail

flutter build ios --simulator --debug -t integration_test/smoke_app.dart
APP=build/ios/iphonesimulator/Runner.app
ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")"
xcrun simctl install "$SIM" "$APP"
xcrun simctl launch "$SIM" "$ID"

report() {
  xcrun simctl spawn "$SIM" log show --last 10m --style compact \
    --predicate "process == \"Runner\" AND eventMessage CONTAINS \"$1\""
}
line=
for _ in $(seq 60); do
  line="$(report MESH_SMOKE | grep -m1 MESH_SMOKE || true)"
  [ -n "$line" ] && break
  sleep 3
done
echo "simulator: ${line:-no report within three minutes}"
case "$line" in
  *'MESH_SMOKE ok '*) ;;
  *) report flutter | tail -60; exit 1 ;;
esac
