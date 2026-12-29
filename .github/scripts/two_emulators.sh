#!/usr/bin/env bash
# Runs the example's two-phone test on two Android emulators. Emulators on
# one host share a virtual Bluetooth medium, so this is a real exchange
# between two Android Bluetooth stacks: advertising, scanning, GATT, chunked
# writes and the answer coming back.
#
# Expects to run in the app's folder (the example, or the one fresh_app.sh
# makes of it), with emulator-5554 already up. Builds the app and starts the
# second emulator itself.
set -euo pipefail

API="${1:-34}"
APP=com.fluttermeshnetwork.flutter_mesh_network_example
APK=build/app/outputs/flutter-apk/app-debug.apk

# Built in the step that runs the tests. An APK from an earlier step can be
# signed with another debug key than the test builds are (seen with Android
# Gradle Plugin 9): installing the test build then removes the app, and with
# it the permissions granted below.
flutter build apk --debug

echo "::group::Second emulator"
echo no | avdmanager create avd --force -n phone-b \
  --abi google_apis/x86_64 --package "system-images;android-${API};google_apis;x86_64"
nohup "$ANDROID_HOME/emulator/emulator" -avd phone-b -port 5556 -no-snapshot-save \
  -no-window -gpu swiftshader_indirect -noaudio -no-boot-anim -camera-back none \
  > /tmp/phone-b.log 2>&1 &
adb -s emulator-5556 wait-for-device
timeout 900 adb -s emulator-5556 shell \
  'while [ "$(getprop sys.boot_completed)" != "1" ]; do sleep 2; done'
adb devices
echo "::endgroup::"

# install -g grants the runtime permissions; the test builds replace the app
# and keep them.
for device in emulator-5554 emulator-5556; do
  adb -s "$device" install -g "$APK"
done

# The receiver first. It waits for the sender, whose build can only start
# when the receiver's is over (one Gradle build at a time in this folder).
flutter test integration_test/two_phones_test.dart -d emulator-5554 \
  --dart-define=ROLE=receiver --dart-define=WAIT_SECONDS=900 > /tmp/receiver.log 2>&1 &
receiver=$!
if ! timeout 900 bash -c \
  "until adb -s emulator-5554 shell pidof $APP > /dev/null 2>&1; do sleep 3; done"; then
  echo "The receiver did not start"; cat /tmp/receiver.log; exit 1
fi
echo "Receiver is up; starting the sender"

sender_status=0
flutter test integration_test/two_phones_test.dart -d emulator-5556 \
  --dart-define=ROLE=sender --dart-define=WAIT_SECONDS=420 || sender_status=$?

receiver_status=0
wait "$receiver" || receiver_status=$?
echo "::group::Receiver log"
cat /tmp/receiver.log
echo "::endgroup::"
echo "sender: $sender_status, receiver: $receiver_status"
[ "$sender_status" -eq 0 ] && [ "$receiver_status" -eq 0 ]
