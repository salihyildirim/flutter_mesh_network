# flutter_mesh_network example

A minimal offline chat. Every phone that runs it joins the same demo
network; messages hop from phone to phone over Bluetooth Low Energy with no
internet.

## Run it

Use two physical phones (the iOS simulator has no Bluetooth):

```console
cd example
flutter run
```

The `android` and `ios` folders are those of the newest stable Flutter. On
an older one, delete them and run `flutter create --platforms=android,ios .`
followed by the Android and iOS steps of the package README.

Press **play** on both phones, allow the Bluetooth permission, then press
**send**. The title shows how many phones are in range. A message of your
own reads "waiting for a phone in range" until another phone has taken it,
then "sent".

## What it shows

- One `MeshNetwork` for the whole app, started and stopped by the user.
- `MeshNetwork.requestPermissions()` before `start()`.
- `onMessage` (your own messages included), `onMessageAccepted` for the
  "sent" state, `neighborCount` and `pendingCount`.

The demo key in `lib/main.dart` is public: a real app generates its own
32-byte key and shares it out of band (for example as a QR code).

## One device: the platform smoke test

`integration_test/platform_smoke_test.dart` starts the mesh on whatever the
device is (an emulator or a simulator will do), keeps a message and stops,
and checks that a transport the app is not set up for is refused by name.
CI runs it on Android 16, 14 and 11 emulators.

```console
flutter test integration_test/platform_smoke_test.dart -d DEVICE
```

`integration_test/smoke_app.dart` is the same as an app that reports in one
line of the device log, for where no test framework can attach reliably. CI
runs it in release builds on the Android emulators and on iOS simulators.

## Two Android emulators

Recent Android emulators share a virtual Bluetooth medium, so two of them
can exchange messages. Grant the Bluetooth permissions first
(`adb shell pm grant ...`), then start the receiver and the sender:

```console
flutter test integration_test/two_phones_test.dart -d emulator-5554 --dart-define=ROLE=receiver
flutter test integration_test/two_phones_test.dart -d emulator-5556 --dart-define=ROLE=sender
```
