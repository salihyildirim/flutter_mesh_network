#!/usr/bin/env bash
# The plugin in a release build, which is what apps ship: shrunk by R8 and
# compiled ahead of time. Builds the app around
# integration_test/release_smoke.dart, runs it on emulator-5554 and waits
# for the line it reports in.
#
#   release_smoke.sh true|false    (whether Bluetooth must come up)
#
# Expects to run in the app's folder with the emulator up.
set -euo pipefail

EXPECT_BLE="$1"
APP=com.fluttermeshnetwork.flutter_mesh_network_example

flutter build apk --release --target-platform android-x64 \
  -t integration_test/release_smoke.dart --dart-define=EXPECT_BLE="$EXPECT_BLE"
adb -s emulator-5554 install -r -g build/app/outputs/flutter-apk/app-release.apk
adb -s emulator-5554 logcat -c
adb -s emulator-5554 shell am start -n "$APP/.MainActivity"

line=
for _ in $(seq 60); do
  line="$(adb -s emulator-5554 logcat -d -s flutter | grep -m1 MESH_RELEASE_SMOKE || true)"
  [ -n "$line" ] && break
  sleep 3
done
echo "release build: ${line:-no report within three minutes}"
case "$line" in
  *'MESH_RELEASE_SMOKE ok '*) ;;
  *) adb -s emulator-5554 logcat -d | tail -150; exit 1 ;;
esac
