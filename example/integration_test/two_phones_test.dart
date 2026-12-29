// Two real devices (or two emulators sharing virtual Bluetooth) exchange a
// message over BLE and answer it: scanning, advertising, the GATT server, the
// link identity, chunked writes and relaying back, on the real Bluetooth stack.
//
// Start the receiver first, then the sender, each on its own device:
//   flutter test integration_test/two_phones_test.dart -d DEVICE_1 --dart-define=ROLE=receiver
//   flutter test integration_test/two_phones_test.dart -d DEVICE_2 --dart-define=ROLE=sender
// Bluetooth permissions must already be granted (adb shell pm grant ...).

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _role = String.fromEnvironment('ROLE');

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
      final me = _role == 'sender' ? 'phone-a' : 'phone-b';
      final peer = _role == 'sender' ? 'phone-b' : 'phone-a';
      await mesh.start(userId: me, userName: me);
      final started = DateTime.now();
      debugPrint('[$me] started: ${mesh.activeTransports} ${mesh.bleStatus}');

      final got = Completer<MeshMessage>();
      final sub = mesh.onMessage.listen((m) {
        if (m.senderId == peer && !got.isCompleted) got.complete(m);
      });

      Timer? again;
      if (_role == 'sender') {
        // Keep offering until the receiver shows up (store-and-forward also does).
        var n = 0;
        Future<void> send() => mesh.sendText('merhaba-${n++} ${'x' * 300}');
        await send();
        again = Timer.periodic(const Duration(seconds: 20), (_) => send());
      }

      final m = await got.future.timeout(const Duration(seconds: 150));
      final took = DateTime.now().difference(started);
      debugPrint(
        '[$me] got "${m.payload.split(' ').first}" from ${m.senderId} '
        'after ${took.inSeconds}s, hops ${m.hopCount}',
      );
      if (_role == 'receiver') {
        await mesh.sendText('cevap: ${m.payload.split(' ').first}');
        // Give the answer time to leave before the test (and the app) ends.
        final deadline = DateTime.now().add(const Duration(seconds: 60));
        while (DateTime.now().isBefore(deadline)) {
          await t.pump(const Duration(seconds: 1));
          final n = mesh.knownNodes[peer];
          if (n?.lastSighted != null &&
              DateTime.now().difference(started) >
                  const Duration(seconds: 15)) {
            break;
          }
        }
      } else {
        expect(m.payload, startsWith('cevap: merhaba-'));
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
      again?.cancel();
      await sub.cancel();
      await mesh.dispose();
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
