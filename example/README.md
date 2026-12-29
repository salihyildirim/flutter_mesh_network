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

## Two Android emulators

Recent Android emulators share a virtual Bluetooth medium, so two of them
can exchange messages. Grant the Bluetooth permissions first
(`adb shell pm grant ...`), then start the receiver and the sender:

```console
flutter test integration_test/two_phones_test.dart -d emulator-5554 --dart-define=ROLE=receiver
flutter test integration_test/two_phones_test.dart -d emulator-5556 --dart-define=ROLE=sender
```
