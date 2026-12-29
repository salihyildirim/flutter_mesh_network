// Two real devices (or two emulators sharing virtual Bluetooth) exchange a
// message over BLE and answer it: scanning, advertising, the GATT server, the
// link identity, chunked writes and relaying back, on the real Bluetooth stack.
//
// Start the receiver first, then the sender, each on its own device:
//   flutter test integration_test/two_phones_test.dart -d DEVICE_1 --dart-define=ROLE=receiver
//   flutter test integration_test/two_phones_test.dart -d DEVICE_2 --dart-define=ROLE=sender
// Bluetooth permissions must already be granted (adb install -g, or
// adb shell pm grant ...). WAIT_SECONDS (default 150) is how long each side
// waits for the other. CI runs this on two Android emulators.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _role = String.fromEnvironment('ROLE');
const _waitSeconds = int.fromEnvironment('WAIT_SECONDS', defaultValue: 150);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'two phones: a message over BLE and its answer ($_role)',
    (t) async {
      if (_role != 'sender' && _role != 'receiver') {
        markTestSkipped(
          'needs --dart-define=ROLE=sender|receiver and a second device',
        );
        return;
      }
      final mesh = MeshNetwork(
        config: MeshConfig(
          networkKey: List.generate(32, (i) => (i * 11 + 3) % 256),
          persistData: false,
          enableLogging: true,
        ),
      );
      addTearDown(mesh.dispose);
      final me = _role == 'sender' ? 'phone-a' : 'phone-b';
      final peer = _role == 'sender' ? 'phone-b' : 'phone-a';

      final got = Completer<MeshMessage>();
      final accepted = <String>{};
      final subs = [
        mesh.onMessage.listen((m) {
          if (m.senderId == peer && !got.isCompleted) got.complete(m);
        }),
        mesh.onMessageAccepted.listen((m) => accepted.add(m.id)),
      ];
      addTearDown(() async {
        for (final s in subs) {
          await s.cancel();
        }
      });

      await mesh.start(userId: me, userName: me);
      final started = DateTime.now();
      debugPrint('[$me] started: ${mesh.activeTransports} ${mesh.bleStatus}');

      Timer? again;
      addTearDown(() => again?.cancel());
      if (_role == 'sender') {
        // Keep offering until the receiver shows up (store-and-forward also
        // does). 300 bytes more than fit one write: the frame is chunked.
        var n = 0;
        Future<void> send() => mesh.sendText('merhaba-${n++} ${'x' * 300}');
        await send();
        again = Timer.periodic(const Duration(seconds: 20), (_) => send());
      }

      final m = await got.future.timeout(const Duration(seconds: _waitSeconds));
      final took = DateTime.now().difference(started);
      debugPrint(
        '[$me] got "${m.payload.split(' ').first}" from ${m.senderId} '
        'after ${took.inSeconds}s, hops ${m.hopCount}',
      );

      if (_role == 'receiver') {
        final answer = await mesh.sendText(
          'cevap: ${m.payload.split(' ').first}',
        );
        // The answer must leave before the test (and the app) ends.
        final deadline = DateTime.now().add(const Duration(seconds: 90));
        while (
            !mesh.isAccepted(answer.id) && DateTime.now().isBefore(deadline)) {
          await t.pump(const Duration(seconds: 1));
        }
        expect(
          mesh.isAccepted(answer.id),
          isTrue,
          reason: 'the sender took the answer',
        );
        // The event follows the fact: it is delivered after this code ran.
        await t.pump(const Duration(milliseconds: 200));
        expect(accepted, contains(answer.id));
      } else {
        expect(m.payload, startsWith('cevap: merhaba-'));
        expect(
          accepted,
          isNotEmpty,
          reason: 'the receiver took a message, and the mesh said so',
        );
      }

      final node = mesh.knownNodes[peer];
      debugPrint(
        '[$me] peer node: lastSighted=${node?.lastSighted} rssi=${node?.signalStrength} '
        'neighbours=${mesh.neighborCount} status=${mesh.bleStatus}',
      );
      expect(
        node,
        isNotNull,
        reason: 'the peer is known by its own sealed message',
      );
    },
    timeout: const Timeout(Duration(seconds: _waitSeconds + 180)),
  );
}
