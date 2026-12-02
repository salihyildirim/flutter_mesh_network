# flutter_mesh_network

Offline mesh networking for Flutter: device-to-device messaging over
**Bluetooth LE** (Android ↔ iOS), with no internet, cellular or Wi-Fi
infrastructure. Built for search-and-rescue teams; usable by any app that
must keep working when the network is gone.

- **Flooding with gossip** — every node relays; a message is offered to
  every peer in range and then to each peer that appears later, until it
  expires. Live messages are restored from storage after a restart.
- **Sealed traffic** — set a 32-byte `networkKey` and every frame is
  AES-256-GCM encrypted and authenticated. Outsiders can neither read nor
  inject or alter messages, and other networks are not even written to.
- **Nothing personal on the air** — advertisements carry a network tag and
  a keyed token, never a name or id. Names and positions travel only inside
  (sealed) messages. The device's Bluetooth name is never touched.
- **Hostile-input safe** — everything received is validated and bounded,
  replays are rejected by age, decoding never throws.
- **SOS, commands, beacons** — distress signal with position (sticky until
  its cancellation; late copies cannot undo a newer cancel), application-
  defined commands, location beacons.
- **Testable without radios** — `MeshNetwork.custom()` + an in-memory store
  let you simulate whole networks in unit tests (see `test/support`).

## Quick start

```dart
import 'package:flutter_mesh_network/flutter_mesh_network.dart';

final mesh = MeshNetwork(
  config: MeshConfig(
    serviceName: 'my-app',
    networkKey: teamKey, // 32 random bytes shared by the team (recommended)
  ),
);

mesh.onMessage.listen((m) {
  if (m.senderId != mesh.userId) print('${m.senderName}: ${m.payload}');
});
mesh.onNodeChanged.listen((n) => print('${n.name} seen ${n.lastSeen}'));

if (!await MeshNetwork.requestPermissions()) return; // Android runtime permissions
await mesh.start(userId: myStableRandomId, userName: 'Ahmet');

await mesh.sendText('Bina girişindeyim');
await mesh.sendText('Sadece sana', targetId: 'peer-id');
await mesh.sendCommand('{"type":"locate","target":"t1"}');
await mesh.broadcastLocation(latitude: 39.93, longitude: 32.85);
await mesh.sendSos(latitude: 39.93, longitude: 32.85);
await mesh.cancelSos();

print('${mesh.neighborCount} phones in range, ${mesh.pendingCount} not yet accepted by anyone');

await mesh.dispose();
```

`userId` must be unique in the mesh and stable for as long as peers should
recognise this device: a random id generated once per install is a good
default; a fresh one per session hides the device from long-term tracking.
Only one `MeshNetwork` may exist at a time (the radios are shared); dispose
it before creating another.

## How it works

1. Every node advertises the mesh service UUID plus a 2-byte **network
   tag** and a 6-byte **peer token**, both derived from the network key and
   the user id (plain hashes without a key). Nodes scan for the UUID and
   ignore other networks' tags; a sighting makes the peer a *neighbor*.
2. A message is written to every neighbor over a GATT link (kept open
   between messages) as a length-prefixed frame, in MTU-sized chunks.
3. Each receiver drops duplicates by message id (synchronously, remembered
   until no copy could be accepted any more), reports the message if it is
   for everyone or for this node, and relays it to its own neighbors —
   minus the ones that already have it.
4. Every message stays queued until it expires and is offered to each new
   neighbor exactly once (store-and-forward by gossip). While a message has
   not reached any identified peer, discovery runs continuously. The
   lifetime travels as a *remaining duration*, so peers with wrong clocks
   cannot cut it short or stretch it; the receiver also caps it by the
   message's age.

## Configuration

```dart
const MeshConfig(
  serviceName: 'mesh-net',          // ≤ 15 chars, lowercase + hyphens (nearby only)
  transports: {TransportType.ble},  // add TransportType.nearby to opt in
  networkKey: null,                 // 32 bytes → sealed network (any other length throws)
  maxClockSkew: Duration(hours: 1), // tolerated clock difference between devices
  maxHops: 10,                      // how far THIS node relays
  messageTtl: Duration(hours: 6),
  sosTtl: Duration(hours: 24),
  commandTtl: Duration(minutes: 10),
  maxPayloadBytes: 16 * 1024,
  strategy: TransportStrategy.balanced,
  persistData: true,                // false → nothing is written to disk
  enableLogging: kDebugMode,        // never logs payloads, names, ids or positions
);
```

| Strategy         | Transports used                       | Retry interval |
|------------------|---------------------------------------|----------------|
| `lowPower`       | BLE only                              | 60 s           |
| `balanced`       | all running                           | 30 s           |
| `maxPerformance` | all running                           | 15 s           |
| `emergency`      | all running (set by `sendSos`)        | 10 s           |

Below 15 % battery (`setBatteryLevel`) non-critical traffic uses BLE only
and retries every 120 s.

## Security model

With a `networkKey`:

- Confidentiality and integrity of every message against anyone without
  the key. Frames sealed with another key, or not sealed at all, are
  ignored; peers advertising another network tag are not written to.
- **Replay** is bounded: a message must have been created within
  `maxTtl + maxClockSkew` (25 h by default) by the receiver's clock, and
  its id is remembered — in memory and, with `persistData`, on disk — for
  that whole window. A captured frame cannot be fed back in later.
- **No per-user authentication.** Everyone holding the key is a full member
  and can send anything, including an SOS in another user's name. If your
  app needs "only X may do Y", sign the payload with an app-level key pair
  (e.g. Ed25519) on top of the network key.
- **Advertisements are unauthenticated** by nature: a token can be copied
  to fake presence. A node only becomes a *named* node once sealed traffic
  from that user has been seen; a copied token can at most refresh its
  "last seen" time.
- Key distribution is the app's job (QR code, pre-shared, …). Never ship
  the key in the app binary.

Without a key, traffic is plain JSON readable and forgeable by any BLE
device in range, and tokens are plain hashes of user ids. Use a key for
anything beyond demos.

## Platform support

| Transport                             | Android | iOS   | Cross-platform |
|---------------------------------------|---------|-------|----------------|
| BLE (scan + advertise + GATT)         | 8.0+    | 13.0+ | yes            |
| `nearby` — Wi-Fi Aware                | 8.0+    | —     | Android only   |
| `nearby` — MultipeerConnectivity      | —       | 13.0+ | iOS only       |

### Limits you should know

- **Range.** BLE reaches tens of metres in the open and a few metres through
  concrete. Multi-hop relaying extends this only where phones are actually
  spread along the way.
- **Throughput.** A few KB/s per link. Keep payloads small; the default cap
  is 16 KiB.
- **Clocks.** Devices whose clocks differ by more than `maxClockSkew`
  cannot exchange messages (their frames look too old or too new).
- **iOS in the background** drops the local name from its advertisement
  (the tag and token travel in the name) and moves the service UUID into
  Apple's "overflow area": Android never sees it, and another iPhone sees it
  only when scanning for the service *and* when flutter_blue_plus_darwin
  reports overflow-area UUIDs (9.0.5 drops them; patch
  `advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey]` into the
  service list and override the package in your app). To stay reachable, an
  iPhone keeps links open to up to two peers it can see (Android first), and
  Android writes back over a link an iPhone opened; a message reaches a
  locked iPhone from Android only while such a link is up. iOS reports each
  phone once per scan: while the app is awake the scan is renewed every
  minute, but a suspended app keeps only its held links current. If iOS
  terminates the suspended app, nothing restarts it. Keep the app in the
  foreground whenever you can, and tell users when it is not (a local
  notification).
- **Use your own service UUID** (`MeshConfig.bleServiceUuid`,
  `bleTxCharUuid`): the defaults are the public Nordic UART Service UUIDs,
  so any NUS gadget nearby would be taken for a (token-less) peer.
- **Two-way health**: `bleStatus` tells whether others can reach this phone
  (`discoverable`) and whether it can find them (`discovering`), and why
  not (advertising failed and retried, advertising unsupported by the phone,
  Location off on Android 11 and below).
- **Android in the background** needs a foreground service (type
  `connectedDevice`) to keep running: without one, Android 11+ freezes a
  cached app within seconds of the user switching away, and nothing is
  received. The system also slows scans with the screen off. This package
  does not start a foreground service for you; it does keep the CPU awake
  for a few seconds after each received frame (`WAKE_LOCK`), so a device
  with the screen off processes and relays it before suspending.
- **The iOS simulator has no BLE.** Recent Android emulators (37+) share a
  virtual Bluetooth medium (netsim): two emulators can run
  `example/integration_test/two_phones_test.dart`. Field-test on physical
  devices before relying on it.
- `flutter_blue_plus` (the BLE central) is free for non-profit use and
  requires a license for commercial apps; see its terms.

## Android setup

The plugin declares `BLUETOOTH_ADVERTISE`, `BLUETOOTH_CONNECT` and
`WAKE_LOCK`. Add the rest to your app's `AndroidManifest.xml`:

```xml
<uses-permission android:name="android.permission.BLUETOOTH" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.BLUETOOTH_ADMIN" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />
<uses-permission android:name="android.permission.BLUETOOTH_SCAN" android:usesPermissionFlags="neverForLocation" />
<!-- only with TransportType.nearby -->
<uses-permission android:name="android.permission.NEARBY_WIFI_DEVICES" android:usesPermissionFlags="neverForLocation" />
<uses-feature android:name="android.hardware.wifi.aware" android:required="false" />
```

Call `await MeshNetwork.requestPermissions()` before `start()` (pass
`nearby: true` when the nearby transport is enabled): it asks for
scan/advertise/connect (Android 12+) or fine location (Android 11 and
below), plus nearby Wi-Fi devices for Wi-Fi Aware, and returns whether
everything was granted. `MeshNetwork.activeTransports` is empty after
`start()` when Bluetooth is off or a permission was denied, and
`onActiveTransportsChanged` reports every change — follow it for a
"reachable" indicator: when Bluetooth comes back on, the mesh is usable
only seconds later, once advertising and discovery are re-established.
`MeshNetwork.radioState` tells on / off / unauthorized / unavailable apart
(the reason when nothing is active), and `bluetoothState` is the simple
on/off view.

Minimum SDK: 26.

## iOS setup

`Info.plist`:

```xml
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Finds and messages nearby team devices without internet.</string>
<key>UIBackgroundModes</key>
<array>
  <string>bluetooth-central</string>
  <string>bluetooth-peripheral</string>
</array>
<!-- only with TransportType.nearby -->
<key>NSLocalNetworkUsageDescription</key>
<string>Finds nearby team devices.</string>
<key>NSBonjourServices</key>
<array>
  <string>_my-app._tcp</string>
  <string>_my-app._udp</string>
</array>
```

Works with CocoaPods (`darwin/flutter_mesh_network.podspec`) and Swift
Package Manager (`darwin/flutter_mesh_network/Package.swift`).

## Custom transports and testing without hardware

```dart
final mesh = MeshNetwork.custom(
  config: const MeshConfig(),
  transports: [myTransport], // implements MeshTransport
  store: MemoryMeshStore(),
);
```

A transport encodes outgoing messages with `MeshCodec.encode` and hands
every received frame body to `MeshCodec.decode`; `FrameReader` reassembles
frames from a byte stream. `test/support/fake_air.dart` in this repository
is a complete simulated radio medium; `test/mesh_network_test.dart` shows
multi-hop delivery, gossip to late peers, restart recovery, key isolation
and lifecycle races running on it.

## Migrating from 0.1.x

0.2.0 devices do not talk to 0.1.x devices. See the CHANGELOG for the full
list; in short: Wi-Fi Direct is gone, `nearby` is opt-in, `onMessage` no
longer reports relayed directed messages, `cancelSos()` now notifies peers,
advertisements no longer carry display names, and the plugin asks for its
own permissions.

## License

MIT — see `LICENSE`.
