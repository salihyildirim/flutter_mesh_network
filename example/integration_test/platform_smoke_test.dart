// One device, nobody in range: the plugin registers, this example's platform
// setup is found complete, and the mesh starts, keeps a message and stops —
// on a real Android or iOS runtime instead of the stand-ins of the unit
// tests. CI runs it on Android emulators (and smoke_app.dart, the same as an
// app, in release builds and on iOS simulators).
//
//   flutter test integration_test/platform_smoke_test.dart -d DEVICE
//
// With --dart-define=EXPECT_BLE=true it also demands that Bluetooth comes up
// (advertising, the GATT service and scanning). The Bluetooth permissions
// must then be granted already (adb install -g, or adb shell pm grant ...).

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _expectBle = bool.fromEnvironment('EXPECT_BLE');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'the mesh starts, keeps a message and stops on this platform',
    (t) async {
      final mesh = MeshNetwork(
        config: MeshConfig(
          networkKey: List.generate(32, (i) => (i * 7 + 1) % 256),
          databaseName: 'platform_smoke_test.db',
          enableLogging: true,
        ),
      );
      addTearDown(mesh.dispose);

      if (_expectBle) {
        final granted = await MeshNetwork.requestPermissions().timeout(
          const Duration(seconds: 20),
          onTimeout: () => fail(
            'A permission dialog is waiting: grant the Bluetooth permissions '
            'before the run',
          ),
        );
        expect(granted, isTrue);
      }

      // The setup of this example is complete: no StateError here.
      await mesh.start(userId: 'smoke-test', userName: 'Smoke test');
      expect(mesh.isRunning, isTrue);

      if (_expectBle) {
        bool up() =>
            mesh.bleStatus?.discoverable == true &&
            mesh.bleStatus?.discovering == true;
        final deadline = DateTime.now().add(const Duration(seconds: 45));
        while (!up() && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
        debugPrint(
          'Bluetooth: ${mesh.activeTransports} discoverable='
          '${mesh.bleStatus?.discoverable} discovering='
          '${mesh.bleStatus?.discovering} advertiseFailed='
          '${mesh.bleStatus?.advertiseFailed} advertiseUnsupported='
          '${mesh.bleStatus?.advertiseUnsupported}',
        );
        expect(mesh.activeTransports, contains(TransportType.ble));
        expect(
          mesh.bleStatus?.discoverable,
          isTrue,
          reason: 'advertising and the GATT service are up',
        );
        expect(mesh.bleStatus?.discovering, isTrue, reason: 'scanning');
      }

      // Nobody is in range: the message is stored and waits.
      final sent = await mesh.sendText('hello');
      expect(mesh.isAccepted(sent.id), isFalse);
      expect(mesh.pendingCount, greaterThan(0));
      expect(
        (await mesh.getMessages()).map((m) => m.id),
        contains(sent.id),
        reason: 'the database works on this platform',
      );

      await mesh.stop();
      expect(mesh.isRunning, isFalse);
      expect(mesh.activeTransports, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );

  testWidgets(
    'a transport the app is not set up for is refused by name',
    (t) async {
      // This example declares nothing for the nearby transport.
      final mesh = MeshNetwork(
        config: const MeshConfig(
          transports: {TransportType.ble, TransportType.nearby},
          persistData: false,
        ),
      );
      addTearDown(mesh.dispose);
      await expectLater(
        mesh.start(userId: 'smoke-test', userName: 'Smoke test'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains(
              Platform.isIOS ? 'NSBonjourServices' : 'android.permission.',
            ),
          ),
        ),
      );
      expect(mesh.isRunning, isFalse);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
