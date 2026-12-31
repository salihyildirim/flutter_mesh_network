# flutter_mesh_network

Phone-to-phone messaging for Flutter that needs no internet, no cell
network and no Wi-Fi access point. Phones find each other over **Bluetooth
Low Energy**, relay each other's messages hop by hop, and keep a message
until somebody comes into range to take it. Android and iOS talk to each
other.

```dart
final mesh = MeshNetwork(config: MeshConfig(networkKey: teamKey));
mesh.onMessage.listen((m) => print('${m.senderName}: ${m.payload}'));
await mesh.start(userId: myId, userName: 'Ada');
await mesh.sendText('At the north entrance');
```

## Is this the right package?

**Yes**, when people near each other must stay in touch with no
infrastructure: search-and-rescue and field teams, events and festivals,
hiking and expeditions, classrooms, any app that should keep working when
the network is gone.

**No**, when you need any of these:

- **Distance.** Bluetooth reaches tens of metres in the open, a few metres
  through concrete. Relaying helps only where phones are spread along the
  way.
- **Large data.** Text, positions and small JSON (16 KiB per message by
  default, a few KB/s per link). No files, voice or video.
- **Guaranteed delivery.** A message is delivered when a path of phones
  exists before it expires. Nobody in range means nobody receives it.

## Status of 0.2.1

- **Verified in CI on every change:** 150+ automated tests, including the
  Bluetooth transport running on the real `flutter_blue_plus` Dart code
  over a simulated platform; a brand-new app with this package building
  for Android on every stable Flutter from 3.27 to the newest, and for iOS
  on the oldest, a recent and the newest one, with CocoaPods and with Swift
  Package Manager; the mesh starting on Android 16, 14 and 11 emulators, in
  debug and in release builds, and on iOS simulators; two Android emulators
  exchanging a message and its answer over Android's Bluetooth stack.
- **Not verified yet:** physical phones. Range, behaviour in the pocket and
  the Android ↔ iPhone radio path have not been field-tested. The optional
  `nearby` transport has never run on hardware.

Field-test with your own devices before you rely on it, and please report
what you find.

## Install

```console
flutter pub add flutter_mesh_network
```

Flutter 3.27 or later.

### Android

1. Set the minimum SDK to 26 in `android/app/build.gradle.kts`:
   `minSdk = 26`.
2. Add one line to `android/app/src/main/AndroidManifest.xml`. Android 11
   and below scan for Bluetooth devices only with the location permission:

   ```xml
   <uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />
   ```

   Leave out `android:maxSdkVersion` if your app uses location itself.

Everything else (Bluetooth scan, advertise, connect) is declared by the
plugin and merged into your app. `BLUETOOTH_SCAN` is declared with
`neverForLocation`; if your app derives location from Bluetooth scans, add
`tools:remove="android:usesPermissionFlags"` to your own `BLUETOOTH_SCAN`
element.

### iOS

Add to `ios/Runner/Info.plist`:

```xml
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Finds and messages nearby devices without internet.</string>
<key>UIBackgroundModes</key>
<array>
  <string>bluetooth-central</string>
  <string>bluetooth-peripheral</string>
</array>
```

iOS 13 or later; CocoaPods and Swift Package Manager both work. On Flutter
3.32 and older an app targets iOS 12 unless you changed it: raise *Minimum
Deployments* of the Runner target to 13.0 in Xcode (and `platform :ios` in
`ios/Podfile`, if that line is active), or `pod install` fails.

**The setup is checked for you.** If a required entry is missing,
`start()` and `requestPermissions()` throw a `StateError` whose message
names the entry and the file to add it to, on the first run.

## Quick start

```dart
import 'package:flutter_mesh_network/flutter_mesh_network.dart';

// Once, for the life of the app: a service or singleton, never a widget.
late final MeshNetwork mesh;

Future<void> startMesh({
  required List<int> teamKey, // 32 random bytes shared by the team
  required String installId, // random, generated once per install
}) async {
  mesh = MeshNetwork(config: MeshConfig(networkKey: teamKey));
  mesh.onMessage.listen((m) {
    if (m.senderId == mesh.userId) return; // your own messages are reported too
    print('${m.senderName}: ${m.payload}');
  });

  // Android asks the user here; explain why before you call it.
  if (!await MeshNetwork.requestPermissions()) return;

  await mesh.start(userId: installId, userName: 'Ada');
  await mesh.sendText('At the north entrance');
}
```

- `userId` identifies the device: unique in the mesh and the same on every
  start, 1–128 characters. Generate a random id once per install and store
  it.
- `networkKey` makes the network private (see [Security](#security)).
  Without one, anybody in range can read and forge messages.
- `start()` completes even when Bluetooth is off: the mesh runs and picks
  the radio up when it comes on. Show the user what is going on with
  `onActiveTransportsChanged` and `radioState` (see the recipes).

## The API at a glance

| You want to                    | Use                                                              |
|--------------------------------|------------------------------------------------------------------|
| Message everyone, or one user  | `sendText(text, targetId:)`                                      |
| Send your own data or commands | `sendCommand(json, priority:, maxHops:, ttl:)`                   |
| Raise and cancel an alarm      | `sendSos(latitude:, longitude:)`, `cancelSos()`                  |
| Share a position               | `broadcastLocation(latitude:, longitude:)`                       |
| Receive                        | `onMessage`                                                      |
| Know a message left the phone  | `onMessageAccepted`, `isAccepted(id)`, `pendingCount`            |
| See who is around              | `onNodeChanged`, `knownNodes`, `neighborCount`                   |
| Know whether the mesh works    | `onActiveTransportsChanged`, `radioState`, `bleStatus`           |
| Walk towards a teammate        | `startPeerTracking(nodeId:)`, then `MeshNode.signalStrength`     |
| Read history                   | `getMessages()`, `getNodes()`                                    |
| Save battery                   | `setStrategy(...)`, `setBatteryLevel(...)`                       |

Every send method stores the message, reports it on `onMessage`, offers it
to the phones in range and completes after that first round, which can take
seconds over Bluetooth. Do not make the UI wait for it. Phones that come
into range later still get the message until it expires.

## Recipes

### A team key, shared by QR code

```dart
import 'dart:convert';
import 'dart:math';

final random = Random.secure();
final teamKey = List<int>.generate(32, (_) => random.nextInt(256));
final qrText = base64Encode(teamKey); // show as a QR code; others scan it
```

Store the key in secure storage. Never ship it inside the app.

### A chat with "sent" ticks

```dart
final message = await mesh.sendText(text);
showInChat(message, sent: mesh.isAccepted(message.id));

// One tick: a phone in range took it. Fires later for queued messages.
mesh.onMessageAccepted.listen((m) => markSent(m.id));
```

"Accepted" means the message is on its way, not that the recipient has it.

### A command that must be confirmed

Across several hops only the recipient can say that a message arrived. Have
it answer:

```dart
// Sender
final alarm = await mesh.sendCommand(
  jsonEncode({'type': 'evacuate'}),
  priority: MessagePriority.critical, // overtakes routine traffic
);

// Every phone
mesh.onMessage.listen((m) {
  if (m.type != MessageType.command || m.senderId == mesh.userId) return;
  final Object? body;
  try {
    body = jsonDecode(m.payload);
  } on FormatException {
    return; // never trust what arrives
  }
  if (body is! Map) return;
  if (body['type'] == 'evacuate') {
    soundTheAlarm();
    mesh.sendCommand(jsonEncode({'type': 'ack', 'of': m.id}), targetId: m.senderId);
  } else if (body['type'] == 'ack') {
    markConfirmed(body['of'], by: m.senderId);
  }
});
```

### SOS

```dart
await mesh.sendSos(latitude: lat, longitude: lng); // position is optional
// ...
await mesh.cancelSos();

mesh.onNodeChanged.listen((node) {
  if (node.status == NodeStatus.sos) showAlarmFor(node);
});
```

An SOS travels at the highest priority, lives 24 hours and stays on other
phones until it is cancelled.

### "Is the mesh working?" indicator

```dart
mesh.onActiveTransportsChanged.listen((active) {
  setListening(active.isNotEmpty);
});
MeshNetwork.radioState.listen((state) {
  switch (state) {
    case RadioState.off: showTurnBluetoothOnButton(); // MeshNetwork.requestBluetoothOn()
    case RadioState.unauthorized: askUserToAllowBluetoothInSettings();
    case RadioState.unavailable || RadioState.on: break;
  }
});
```

### Who is here

```dart
final here = mesh.knownNodes.values.where((n) => n.isOnline()).toList();
mesh.onNodeChanged.listen((_) => refreshList());
```

### Your app also uses Bluetooth

`flutter_blue_plus` has one scanner per app. If your app scans for its own
device (a sensor, a LoRa radio), do it inside `withBleScanPaused`, or the
mesh and your code will stop each other's scans:

```dart
final sensor = await mesh.withBleScanPaused(() => findMySensor());
```

### Keep running in the background

- **Android:** run a foreground service of type `connectedDevice` while the
  mesh should stay up. Without one Android freezes the app seconds after
  the user leaves it. This package does not start a service for you.
- **iOS:** with the background modes above the app keeps receiving while it
  is suspended, with limits (see [Limits](#limits)). Tell users to keep the
  app open during an operation.

## Test without phones

`package:flutter_mesh_network/testing.dart` runs whole networks inside a
unit test, on the real routing, queueing and encryption:

```dart
import 'package:flutter_mesh_network/testing.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a message reaches a phone that is two hops away', () async {
    final sim = MeshSimulator();
    final ada = sim.device(), bob = sim.device(), cem = sim.device();
    for (final phone in [ada, bob, cem]) {
      addTearDown(phone.dispose);
    }
    await ada.start(userId: 'ada', userName: 'Ada');
    await bob.start(userId: 'bob', userName: 'Bob');
    await cem.start(userId: 'cem', userName: 'Cem');
    sim.connect(ada, bob); // in range of each other
    sim.connect(bob, cem); // ada and cem are not

    final heard = cem.onMessage.first;
    await ada.sendText('hello');
    expect((await heard).payload, 'hello');
  });
}
```

`sim.disconnect` takes phones out of range and `sim.setRadio(device, on:
false)` switches Bluetooth off. The simulator does not model range, loss,
speed or background limits: those need real devices.

Give your own classes and widgets their `MeshNetwork` through the
constructor and pass `sim.device()` in their tests, widget tests included:
`MeshNetwork()` itself needs the platform's Bluetooth.

## How it works

1. Every phone advertises the mesh service with a 2-byte network tag and a
   4-byte peer token, both derived from the network key. Over Bluetooth
   no name or id is advertised, and the phone's Bluetooth name is not
   touched.
2. A message is written to every phone in range over a GATT link.
3. Each receiver drops copies it has seen, reports the message if it is for
   everyone or for this user, and passes it on to its own neighbours.
4. Every phone keeps a message until it expires and offers it to each phone
   that appears later (store and forward), the most urgent first; of a
   user's position beacons only the newest. Live messages survive an app
   restart.

## Configuration

```dart
MeshConfig(
  networkKey: teamKey,              // 32 bytes: private, sealed network
  bleServiceUuid: '...',            // your own pair of full 128-bit UUIDs
  bleTxCharUuid: '...',             // (xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx)
  maxHops: 10,                      // how far this phone relays
  messageTtl: Duration(hours: 6),   // lifetime of sendText messages
  sosTtl: Duration(hours: 24),
  commandTtl: Duration(minutes: 10),
  maxPayloadBytes: 16 * 1024,       // up to 48 KiB
  maxClockSkew: Duration(hours: 1), // tolerated clock difference
  strategy: TransportStrategy.balanced,
  persistData: true,                // false: nothing is written to disk
  commercialBleLicense: false,      // see Licensing
)
```

The default UUIDs are the public Nordic UART ones, which unrelated gadgets
advertise too: generate your own pair for a real app. All phones of one
network need the same key and UUIDs.

| Strategy         | Retries waiting messages every | Notes                          |
|------------------|--------------------------------|--------------------------------|
| `lowPower`       | 60 s                           | Bluetooth only                 |
| `balanced`       | 30 s                           | default                        |
| `maxPerformance` | 15 s                           |                                |
| `emergency`      | 10 s                           | set by `sendSos`               |

Below 15 % battery (`setBatteryLevel`) waiting messages are retried every
120 s whatever the strategy, an SOS included. A phone that comes into range
is still offered them at once.

## Security

With a `networkKey`:

- Every message is encrypted and authenticated (AES-256-GCM). Outsiders can
  neither read nor forge or alter messages, and over Bluetooth phones of
  other networks are not even written to.
- Replays are bounded, not excluded. A phone that has not seen a captured
  message takes it until the message is older than the longest lifetime of
  the network (`sosTtl`, 24 hours by default) plus `maxClockSkew`, even if
  it was a command meant to live ten minutes. `MeshMessage.createdAt` is
  sealed with the message: compare it with the clock where a late command
  must not be acted on.
- **Everyone who has the key is a full member** and can send anything,
  including messages in another user's name. If your app needs "only X may
  do Y", sign the payload with a per-user key (for example Ed25519).
- Advertisements cannot be authenticated. A device that copies a member's
  token can fake that member's presence and take messages in its place
  (the sender then counts them as accepted); it can neither read nor forge
  them.

Without a key, traffic is plain JSON that any Bluetooth device in range can
read and forge. Use a key for anything beyond a demo.

## Limits

- **Clocks.** Phones whose clocks differ by more than `maxClockSkew` cannot
  exchange messages. A node's SOS state and position follow the sender's
  clock: after that clock is set back, the others keep what it sent before
  until it has passed that time again.
- **A phone that lost what it had.** After a reinstall, on a replacement
  phone under the same `userId`, or after a restart with `persistData:
  false`, the phones that already handed this user a message do not hand
  it over again; it comes from a phone that has not, or not at all. Keep
  `persistData` on where a restart must not lose a live SOS.
- **Backlog.** A phone carries at most 500 live messages at a time; beyond
  that the least urgent go first. After a restart it takes up the 200 most
  urgent again.
- **History.** `getMessages()` is what the mesh still needs, not an archive:
  a message is dropped about a day after it was created
  (`MeshConfig.maxAge`). Keep your own copy of what the app must not lose.
- **Time zones.** Stored messages are dated in the phone's local time. If
  the time zone changes between two runs of the app (travel, daylight
  saving), the messages stored before it are read back shifted by the
  difference, and expire that much early or late.
- **iPhone in the background.** A backgrounded iPhone cannot be discovered
  by Android at all, and by another iPhone only with a patched
  `flutter_blue_plus_darwin` (9.0.5 drops the "overflow area" service
  UUIDs). To stay reachable, an iPhone holds links open to up to two phones
  it can see, and Android answers over a link the iPhone opened. If iOS
  terminates the suspended app, nothing restarts it.
- **Android in the background** needs a foreground service (see above), and
  the system slows scanning while the screen is off.
- **Android 11 and below** scan only while Location is switched on
  (`bleStatus.locationOff` tells you).
- **Simulators.** The iOS simulator has no Bluetooth. Recent Android
  emulators share a virtual Bluetooth medium: two of them can run
  `example/integration_test/two_phones_test.dart`.

### Experimental: `TransportType.nearby`

Wi-Fi Aware on Android and MultipeerConnectivity on iOS, for more
throughput between phones **of the same platform**. Off by default, never
run on hardware, and it needs more setup: on Android declare
`ACCESS_WIFI_STATE`, `CHANGE_WIFI_STATE` and `NEARBY_WIFI_DEVICES` (plus
`ACCESS_FINE_LOCATION` up to Android 12); on iOS add
`NSLocalNetworkUsageDescription` and `NSBonjourServices` with
`_<serviceName>._tcp` and `_<serviceName>._udp`. Enable it with
`MeshConfig(transports: {TransportType.ble, TransportType.nearby})` and
call `requestPermissions(nearby: true)`. `serviceName` is then 1–15
lowercase letters, digits or hyphens (with a letter, no hyphen at either
end, no two in a row).

What Bluetooth guarantees does not hold here yet:

- Discovery shows the `userId` in the clear.
- Networks are told apart by `serviceName` only. Phones of another network
  under the same name are written to (they cannot read sealed messages)
  and count as neighbours and as "accepted by". Give every network its own
  `serviceName`.
- If the radio is not available when `start()` runs, it stays off until
  the next `start()`.

## Troubleshooting

| What you see                                                      | Why                                                  | What to do                                                             |
|-------------------------------------------------------------------|------------------------------------------------------|------------------------------------------------------------------------|
| `StateError` naming `NSBluetoothAlwaysUsageDescription`           | Missing in `Info.plist`                              | Add it (see Install)                                                   |
| `StateError`: `AndroidManifest.xml does not declare ...`          | A permission is missing for this Android version     | Add the line the message names                                         |
| Build fails: `minSdkVersion ... cannot be smaller than version 26`| The app's minimum SDK is lower                       | `minSdk = 26`                                                          |
| `pod install`: `requires a higher minimum iOS deployment version` | The app targets iOS 12                               | Raise the deployment target to 13.0 (see Install)                      |
| `StateError`: `Only one MeshNetwork may exist at a time`          | Created twice, for example in a widget               | Create it once; `dispose()` before making another                      |
| `start()` returns but nothing happens                             | Bluetooth off or permission refused                  | Check `activeTransports`, `radioState`; call `requestPermissions()`    |
| Phones do not find each other                                     | Different key or UUIDs; clocks over an hour apart; Location off on Android 11 and below; the iPhone app is in the background | Check each; see Limits      |
| Android receives only while the app is open                       | No foreground service                                | Add one (type `connectedDevice`)                                       |
| `ArgumentError` on send                                           | Payload over `maxPayloadBytes`, or too large once encoded (quotes, backslashes and control characters grow) | Send less, or raise the limit (48 KiB at most) |
| `ArgumentError` when the network is created                       | A setting that cannot work: the message names it     | Lifetimes and intervals must be positive; see Configuration           |
| Nothing works in the iOS simulator                                | It has no Bluetooth                                  | Use devices, or `MeshSimulator` in tests                               |

Set `MeshConfig(enableLogging: true)` to see what the mesh does. Logs never
contain payloads, names, ids or positions.

## AI coding assistants

The package ships [agent skills](https://dart.dev/tools/pub/package-skills)
that teach Claude Code, Cursor, Copilot, Gemini and other assistants how to
set it up, use it and test with it. In your app:

```console
dart run skills@ get --package flutter_mesh_network --all
```

It installs the three skills where the assistant in your project looks for
them (`--agent claude`, `cursor`, `copilot`, … chooses one). On a Dart SDK
that does not know the `skills@` form yet:

```console
dart pub global activate skills
dart pub global run skills get --package flutter_mesh_network --all
```

## Custom transports

`MeshNetwork.custom(config:, transports:, store:)` runs the mesh on your
own radio (a LAN, LoRa, a serial link): implement `MeshTransport`, encode
with `MeshCodec.encode`, hand received frame bodies to `MeshCodec.decode`
and reassemble byte streams with `FrameReader`.

## Licensing

This package is MIT licensed. Its Bluetooth transport is built on
[`flutter_blue_plus`](https://pub.dev/packages/flutter_blue_plus), which is
free for personal, nonprofit and educational use and **requires a paid
license for commercial use**. The package declares your license type to
`flutter_blue_plus` for you: nonprofit by default. If your app is
commercial, buy their license and set
`MeshConfig(commercialBleLicense: true)`.

## Migrating from 0.1.x

0.1.x did not work between real phones (advertising failed on Android, the
iOS build was broken) and its wire format is gone: 0.2.0 phones do not talk
to 0.1.x phones. Update every device. In code:

- `start()` takes `userId` and `userName` only.
- Wi-Fi Direct is removed. `nearby` is opt-in and experimental.
- `MeshNode.id` is the user id you passed to `start()`, not a Bluetooth
  address. `MeshNode.role` and `batteryLevel` are gone.
- Create one `MeshNetwork` and keep it; a second one throws.
- `onMessage` reports your own messages too: filter on `senderId`.
- Call `MeshNetwork.requestPermissions()` instead of a permission package.
- Stored messages are kept as history and not sent again; stored nodes are
  rebuilt.

The CHANGELOG has the full list.

## License

MIT, see `LICENSE`.
