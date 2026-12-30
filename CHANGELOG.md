## 0.2.0

A rewrite of the protocol, the routing and the native layers.

0.1.x did not work between real phones: Android advertising failed for all
but the shortest user names, the iOS build was broken under CocoaPods and
traffic was unencrypted. **0.2.0 does not talk to 0.1.x; update every
device.** See "Migrating from 0.1.x" in the README.

**Tested in CI:** 130+ unit tests (the Bluetooth transport runs on the real
flutter_blue_plus Dart code over a simulated platform, and each fix was
checked by breaking it on purpose); a brand-new app with the package
building for Android on every stable Flutter from 3.27 to the newest, and
for iOS on the oldest, a recent and the newest one, with CocoaPods and with
Swift Package Manager; the mesh starting on Android 16, 14 and 11 emulators,
in debug and in release builds, and on iOS simulators; two Android emulators
exchanging a message and its answer over Android's Bluetooth stack. **Not
yet field-tested on physical phones.** The optional `nearby` transport has
never run on hardware.

### Breaking

- New wire format and advertisement layout.
- `start()` takes `userId` and `userName` only. Positions travel in
  messages (`broadcastLocation`, `sendSos`), never in advertisements.
- Only one `MeshNetwork` may exist at a time; a second one throws.
- Wi-Fi Direct is removed: `TransportType.wifiDirect`,
  `MeshConfig.wifiDirectPort`, `bleRxCharUuid` and
  `locationBroadcastInterval` are gone. It never established a connection.
- `TransportType.nearby` is opt-in (`MeshConfig.transports`) and
  experimental. Bluetooth LE is the only transport by default.
- `onMessage` reports messages for this user or for everyone, plus the
  user's own. Relays no longer see directed messages they pass on.
- `MeshNode.id` is the user id, not a Bluetooth address. `MeshNode.role`,
  `MeshNode.batteryLevel` and `NodeRole` are removed; `NodeStatus` is
  `active` or `sos`.
- `cancelSos()` now tells the other phones (it used to change local state
  only, so an SOS never ended elsewhere) and returns the message, as does
  `broadcastLocation()`.
- `pendingCount` counts messages no identified peer has accepted yet.
- `MeshTransport` changed for custom transports: `start({userId})`,
  `broadcast` returns the keys of the peers that accepted, `activity`,
  `sightings`, `setUrgentDiscovery`.
- `MeshConfig.enableLogging` defaults to `kDebugMode`.
- Android: minimum SDK 26. The plugin declares the Bluetooth permissions
  itself; the app adds `ACCESS_FINE_LOCATION` for Android 11 and below.
- Requires Flutter 3.27 (Dart 3.6) or later: the oldest on which the
  package and its dependencies build. iOS 13 or later, as before; an app
  that still targets iOS 12 has to raise its deployment target.
- Requires flutter_blue_plus 2.3.4 or later. `cryptography` is new, `uuid`
  is no longer used.
- The local database is upgraded in place: messages are kept, the node
  table is rebuilt.

### Added

- **Encryption.** `MeshConfig.networkKey` (32 bytes) seals every message
  with AES-256-GCM; phones of other networks are ignored and not written
  to. Advertisements carry a network tag and a keyed token, never a name or
  an id, and the phone's Bluetooth name is left alone.
- **Android and iOS interoperate**, including an iPhone whose app is in the
  background (it keeps links open; Android answers over them).
- **Store and forward.** A message is kept until it expires and offered to
  every phone that comes into range, also after an app restart.
- **Did it go out?** `onMessageAccepted` and `isAccepted(id)` report when
  the first phone in range has taken a message.
- **Setup that explains itself.** `MeshNetwork.requestPermissions()` asks
  for what the transports need, and a missing manifest permission or
  `Info.plist` entry throws a `StateError` that names it (instead of a mesh
  that silently sees nobody, or iOS terminating the app).
- **Mistakes that used to fail silently now throw `ArgumentError`:** a
  `userId` or `userName` over 128 characters and an empty `targetId` (other
  phones dropped such messages), a BLE UUID that is not in full 128-bit
  form (Android could not advertise it) and, with the nearby transport, a
  `serviceName` the platforms refuse.
- **Health.** `onActiveTransportsChanged`, `radioState`, `bleStatus` and
  `onBleStatusChanged`, `neighborCount`, `isSealed`.
- **Test without phones.** `package:flutter_mesh_network/testing.dart` has
  `MeshSimulator`: several real `MeshNetwork`s on a simulated radio, in a
  unit test.
- `sendCommand(payload, priority:, maxHops:, ttl:)`; critical commands
  overtake routine traffic on the radio.
- `sendSos()` works without a position.
- `startPeerTracking()` / `stopPeerTracking()` with `MeshNode.signalAt` and
  `lastSighted`, to guide a user towards a teammate's phone;
  `startDeviceScan()` / `onDeviceSighted` for raw advertisements.
- `withBleScanPaused()` for apps that use flutter_blue_plus themselves.
- `MeshNetwork.custom()`, `MeshTransport`, `MeshCodec`, `FrameReader`,
  `MeshStore` and `MemoryMeshStore` for your own transports and storage.
- `MeshConfig`: `transports`, `commandTtl`, `maxClockSkew`,
  `maxPayloadBytes`, `persistData`, `commercialBleLicense` (the
  flutter_blue_plus license type declared on your behalf).
- Agent skills for AI coding assistants (`dart run skills@ get`).

### Fixed

- Android: advertising failed whenever the user name was longer than four
  characters (the packet overflowed), so phones never found each other.
- Android: the phone's Bluetooth name was overwritten, and reset to the
  model name on stop.
- iOS: the plugin did not build with CocoaPods (the podspec was not where
  Flutter looks for it), and received nothing once built (the method
  channels were released).
- Android: Flutter 3.44 and later warned in every app that this plugin
  applies the Kotlin Gradle plugin and will stop building; older Flutter
  warned that it needs Android SDK 36. The plugin now builds without a
  warning from Flutter 3.27 to the newest, also with the Android Gradle
  Plugin's built-in Kotlin, and compiles against the app's SDK.
- Messages larger than one Bluetooth packet did not get through (no MTU
  negotiation, no framing).
- Advertising and the GATT server did not come back after Bluetooth was
  switched off and on.
- Concurrent Bluetooth operations tore each other's connections down; radio
  work is now serialised by priority.
- An SOS could not be cancelled on other phones, and a late copy of an old
  SOS could undo its cancellation.
- Everything received is validated and bounded; decoding never throws;
  replays are rejected by age.

## 0.1.3

- Fix BLE advertising crash on Android SDK 36.

## 0.1.2

- Add Swift Package Manager support.
- Complete API documentation.

## 0.1.1

- Upgrade flutter_blue_plus to ^2.2.1.

## 0.1.0

- Initial release.
