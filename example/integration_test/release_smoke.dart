// The platform smoke test for a release build, where code shrinking and
// ahead-of-time compilation happen and no test framework can attach. An app
// that starts the mesh, keeps a message, and reports in one line of the
// device log:
//
//   flutter build apk --release -t integration_test/release_smoke.dart
//   (install and start it, then look for MESH_RELEASE_SMOKE in the log)
//
// With --dart-define=EXPECT_BLE=true Bluetooth must come up as well; grant
// the permissions first (adb install -g). CI runs it on Android emulators.

import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_mesh_network/flutter_mesh_network.dart';

const _expectBle = bool.fromEnvironment('EXPECT_BLE');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  String result;
  try {
    result = await _run().timeout(const Duration(seconds: 90));
  } catch (e) {
    result = 'failed: $e';
  }
  // debugPrint prints in release builds too.
  debugPrint('MESH_RELEASE_SMOKE $result');
}

Future<String> _run() async {
  final mesh = MeshNetwork(
    config: MeshConfig(
      networkKey: List.generate(32, (i) => (i * 7 + 1) % 256),
      databaseName: 'release_smoke.db',
    ),
  );
  if (_expectBle && !await MeshNetwork.requestPermissions()) {
    return 'failed: the Bluetooth permissions are not granted';
  }
  await mesh.start(userId: 'release-smoke', userName: 'Release smoke');

  bool bleUp() =>
      mesh.bleStatus?.discoverable == true &&
      mesh.bleStatus?.discovering == true;
  if (_expectBle) {
    final deadline = DateTime.now().add(const Duration(seconds: 45));
    while (!bleUp() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }
  final sent = await mesh.sendText('hello');
  final stored = (await mesh.getMessages()).any((m) => m.id == sent.id);
  final report = 'running=${mesh.isRunning} '
      'discoverable=${mesh.bleStatus?.discoverable} '
      'discovering=${mesh.bleStatus?.discovering} stored=$stored';
  final ok = mesh.isRunning && stored && (!_expectBle || bleUp());
  await mesh.stop();
  return '${ok ? 'ok' : 'failed:'} $report';
}
