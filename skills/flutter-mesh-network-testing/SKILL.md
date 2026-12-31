---
name: flutter-mesh-network-testing
description: >-
  Use when writing or fixing tests for code that uses flutter_mesh_network,
  or when asked to verify mesh behaviour without phones: simulating several
  devices, radio range, relaying, Bluetooth switched off, and what still has
  to be checked on physical devices.
---

# Test code that uses flutter_mesh_network

`package:flutter_mesh_network/testing.dart` provides `MeshSimulator`: real
`MeshNetwork` objects on a simulated radio. Routing, relaying, queueing,
expiry and encryption run exactly as on phones.

## Guidelines

* Never construct `MeshNetwork(...)` in a unit or widget test: it needs the
  platform's Bluetooth. Create devices with `MeshSimulator().device()`.
* Design app code to receive its `MeshNetwork` through the constructor, so
  a test can pass a simulated device.
* A device is silent until `start(userId:, userName:)` and out of range of
  the others until `sim.connect(a, b)`. Use a different `userId` for each.
* Devices of one network need the same `MeshConfig.networkKey`. Devices
  with different keys do not hear each other, as on phones.
* Delivery is asynchronous. Await the effect (`stream.first`,
  `expectLater(stream, emits(...))`) or call `await pumpEventQueue()` before
  asserting. Do not use fixed sleeps.
* When a second device comes into range within two seconds of another,
  queued messages reach it up to two seconds later. Await the effect with
  the default test timeout instead of asserting at once.
* In `testWidgets`, `await tester.pump()` delivers what was sent; devices
  start, stop and dispose on the fake clock.
* `onMessage` reports a device's own messages too. Filter on `senderId` in
  assertions.
* Dispose every device in `tearDown`.
* Simulate Bluetooth off with `sim.setRadio(device, on: false)` and walking
  out of range with `sim.disconnect(a, b)`.
* The simulator does not model range, packet loss, speed, permissions,
  platform setup or background limits. Say so when reporting results, and
  list what must be checked on physical phones.

### Checklist for physical phones

* Two phones at least; include an Android phone and an iPhone if the app
  supports both.
* Send in both directions with the apps open, then with one screen locked,
  then with one app in the background.
* Switch Bluetooth off and on while the mesh runs; the mesh must recover.
* Walk apart until messages stop, then come back: queued messages arrive.
* Android 11 or older: repeat with Location switched off (scanning stops;
  `bleStatus.locationOff` is true).

## Examples

### Relaying and store-and-forward

```dart
import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_mesh_network/testing.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late MeshSimulator sim;
  final devices = <MeshNetwork>[];

  Future<MeshNetwork> device(String id) async {
    final mesh = sim.device();
    devices.add(mesh);
    await mesh.start(userId: id, userName: id);
    return mesh;
  }

  setUp(() => sim = MeshSimulator());

  tearDown(() async {
    for (final d in devices) {
      await d.dispose();
    }
    devices.clear();
  });

  test('a message reaches a phone two hops away', () async {
    final ada = await device('ada'), bob = await device('bob'), cem = await device('cem');
    sim.connect(ada, bob);
    sim.connect(bob, cem);

    final heard = cem.onMessage.first;
    await ada.sendText('hello');
    final message = await heard;

    expect(message.payload, 'hello');
    expect(message.senderId, 'ada');
    expect(message.hopCount, 1);
  });

  test('a message sent with nobody around is delivered later', () async {
    final ada = await device('ada'), bob = await device('bob');
    final sent = await ada.sendText('anyone?');
    expect(ada.isAccepted(sent.id), isFalse);

    final heard = bob.onMessage.first;
    sim.connect(ada, bob);
    expect((await heard).payload, 'anyone?');
    expect(ada.isAccepted(sent.id), isTrue);
  });

  test('with Bluetooth off nothing is active', () async {
    final ada = await device('ada');
    sim.setRadio(ada, on: false);
    expect(ada.activeTransports, isEmpty);
  });
}
```

### Testing your own class

```dart
import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_mesh_network/testing.dart';
import 'package:flutter_test/flutter_test.dart';

/// App code under test: it receives its mesh, it does not create it.
class Inbox {
  Inbox(MeshNetwork mesh) {
    mesh.onMessage.listen((m) {
      if (m.senderId != mesh.userId) texts.add(m.payload);
    });
  }

  final texts = <String>[];
}

void main() {
  test('the inbox shows what others send, not our own messages', () async {
    final sim = MeshSimulator();
    final mine = sim.device(), other = sim.device();
    addTearDown(mine.dispose);
    addTearDown(other.dispose);
    final inbox = Inbox(mine);
    await mine.start(userId: 'me', userName: 'Me');
    await other.start(userId: 'you', userName: 'You');
    sim.connect(mine, other);

    await mine.sendText('from me');
    await other.sendText('from you');
    await pumpEventQueue();

    expect(inbox.texts, ['from you']);
  });
}
```
