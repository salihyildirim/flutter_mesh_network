## 0.2.1

Fixes from two reviews of 0.2.0, one of them independent, each with a test
that fails without it. No wire change and no change to a method signature:
0.2.1 phones talk to 0.2.0 phones.

### Fixed: delivery

- A phone that came into range later got only 20 of the messages still
  alive, however long it stayed. Every live message is offered now: the
  most urgent first, the rest in turns.
- An SOS that one phone had already taken was offered to a newcomer after
  every waiting routine message, and was the first to go from a full
  queue. Urgency decides both now.
- A phone that came into range later showed a teammate's oldest position
  still on the air instead of the newest. An older position no longer
  replaces a newer one.
- After the app was restarted, an older message that arrived late could
  undo a newer one: a cancellation from before the current SOS cleared it,
  an earlier position replaced the newest. What was received before the
  restart and is still alive counts again, also against what arrives while
  `start()` is still reading the store.
- An alarm for a phone known under two Bluetooth addresses could go to the
  one that no longer answered while the other was in range.
- Calling `setBatteryLevel()` or `setStrategy()` more often than the retry
  interval kept waiting messages from being retried at all.
- After the phone's clock was set back, phones coming into range were not
  offered the waiting messages until the clock had caught up.
- A message that expired while a retry round was under way was still sent
  and reported as accepted.
- A message that a phone had received and could pass on to nobody kept
  that phone in its power-hungry urgent discovery until the message
  expired, and counted in `pendingCount`. Both look at this user's own
  messages now.
- With a store that forgets (a custom `MeshStore`, or the in-memory one
  once it is full) a live SOS could be reported and relayed a second time
  after some 8000 newer messages.
- A `commandTtl` longer than `sosTtl` and `messageTtl` did not work:
  receivers cut such commands short or refused them. `MeshConfig.maxTtl`
  is the longest of the three now.
- A payload within `maxPayloadBytes` that no longer fits a frame once
  encoded (mostly quotes, backslashes or control characters) was accepted
  and never delivered. Sending it throws `ArgumentError`.

### Fixed: start, stop and dispose

- What a peer wrote to a phone while `stop()` or `dispose()` ran was
  acknowledged and then dropped, and a message being stored at that moment
  was never reported. The radios stop first now and the router last.
- `stop()` left the phone connectable for the seconds it took to close its
  links; a phone that connected then showed up as a neighbour after the
  next `start()`.
- A `MeshNetwork` created and started while the previous one was still
  being disposed could end up deaf: the old one took the radio down under
  it. `start()` waits for it, ten seconds at most.
- `dispose()` did not complete while a listener of one of the streams was
  paused.
- `sendSos()` before `start()` threw but left the emergency strategy on,
  and `cancelSos()` switched off an emergency strategy the app had chosen
  itself.

### Fixed: storage

- `getMessages()` also returned the directed messages a phone had only
  relayed for others. It returns what this user sent and received.
- Old messages were removed from the database only after 30 minutes of
  running, so an app used in short sessions kept them for ever. They are
  removed at `start()` as well.
- After an upgrade from 0.1.x the messages 0.1.x had stored went out again
  as live traffic, an SOS cancelled long ago included. They are kept as
  history only.
- The in-memory store (`persistData: false`) dropped its oldest message
  when full, even an SOS. It drops the least urgent one.
- A `MeshConfig` with a zero or negative lifetime or interval was accepted
  in release builds and delivered nothing. Creating the network throws
  `ArgumentError`.
- In release builds every error line of the log ended in ": null".

### Fixed: tests, example and documentation

- In a widget test `stop()` and `dispose()` never completed on the test's
  fake clock, also for a simulated device: the test ended with "A Timer is
  still pending".
- In a file of widget tests only the first test could start a
  `MeshNetwork`: the answer of the setup check was kept as a future of
  that test's zone.
- `MeshSimulator`: a device that started while already in range was not
  discovered, and devices with different network keys counted each other
  as neighbours.
- The example app could neither send nor show a notice: its screen sat
  above `MaterialApp`.
- The alarm recipe of the bundled AI skill lost a confirmation that
  arrived before `sendCommand` had returned.
- The README promised more than the code does about replays, retries on a
  low battery and the experimental `nearby` transport. It says what
  happens (see "Security", "Configuration" and "Limits").

### Changed

- `pendingCount` counts this user's own messages only (see above).
- Of a user's position beacons (`broadcastLocation`) only the newest is
  kept for the phones that appear later: less radio time, and the position
  they get is the current one. `isAccepted` is `false` for a beacon that a
  newer one replaced.
- With logging on, the log says why a readable message was refused ("Too
  old", "Created in the future", "Payload too large"): the signs of clocks
  that are apart or of different limits.
- For a custom `MeshTransport`: the mesh listens to `messages` and
  `sightings` before it calls `start()`, and takes what they emit until
  `stop()` has returned.
- `MeshMessage.canForward` and `MeshStore.messageExists` are deprecated.
  The mesh never used them; they go in 0.3.0.

### Known limits

- A captured message is taken by a phone that has not seen it until it is
  older than the longest lifetime in use plus `maxClockSkew` (25 hours by
  default), whatever its own lifetime was. Compare `MeshMessage.createdAt`
  where a late command must not be acted on.
- A phone that lost what it had received (reinstall, replacement phone
  under the same `userId`, restart with `persistData: false`) is not
  offered it again by the phones that already handed it over.
- Stored messages are dated in the phone's local time: after a time-zone
  change between two runs of the app they are read back shifted by the
  difference (see "Limits" in the README).
- Still not field-tested on physical phones.

### Tests

- 190+ unit tests; every fix was reverted on its own to see a test fail.
  The SQLite store now runs on a real SQLite in the test suite, including
  a database written by 0.1.3, and the example app is driven through
  start, send and stop.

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
  with AES-256-GCM; phones of other networks are ignored and, over
  Bluetooth, not written to. Bluetooth advertisements carry a network tag
  and a keyed token, never a name or an id, and the phone's Bluetooth name
  is left alone.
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
