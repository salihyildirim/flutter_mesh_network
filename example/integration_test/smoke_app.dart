// The platform smoke test as an app, for where no test framework can attach
// reliably: a release build (code shrinking, ahead-of-time compilation) and
// a simulator in CI. It starts the mesh, keeps a message, stops, checks that
// a transport the app is not set up for is refused by name, and reports in
// one line of the device log:
//
//   flutter build apk --release -t integration_test/smoke_app.dart
//   flutter build ios --simulator -t integration_test/smoke_app.dart
//   (install and start it, then look for MESH_SMOKE in the log)
//
// With --dart-define=EXPECT_BLE=true Bluetooth must come up as well; grant
// the permissions first (adb install -g). CI runs it in release builds on
// Android emulators and on iOS simulators.

import 'dart:async';
import 'dart:io';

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
  debugPrint('MESH_SMOKE $result');
}

Future<String> _run() async {
  final mesh = MeshNetwork(
    config: MeshConfig(
      networkKey: List.generate(32, (i) => (i * 7 + 1) % 256),
      databaseName: 'smoke_app.db',
    ),
  );
  if (_expectBle && !await MeshNetwork.requestPermissions()) {
    return 'failed: the Bluetooth permissions are not granted';
  }
  // The setup of this example is complete: no StateError here.
  await mesh.start(userId: 'smoke-app', userName: 'Smoke app');

  bool bleUp() =>
      mesh.bleStatus?.discoverable == true &&
      mesh.bleStatus?.discovering == true;
  if (_expectBle) {
    final deadline = DateTime.now().add(const Duration(seconds: 45));
    while (!bleUp() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }
  // Nobody is in range: the message is stored and waits.
  final sent = await mesh.sendText('hello');
  final stored = (await mesh.getMessages()).any((m) => m.id == sent.id);
  final started = mesh.isRunning && stored && (!_expectBle || bleUp());
  final report = 'running=${mesh.isRunning} '
      'discoverable=${mesh.bleStatus?.discoverable} '
      'discovering=${mesh.bleStatus?.discovering} stored=$stored';
  await mesh.stop();
  final stopped = !mesh.isRunning;
  await mesh.dispose();

  // This example declares nothing for the nearby transport.
  final unconfigured = MeshNetwork(
    config: const MeshConfig(
      transports: {TransportType.ble, TransportType.nearby},
      persistData: false,
    ),
  );
  var refused = false;
  try {
    await unconfigured.start(userId: 'smoke-app', userName: 'Smoke app');
  } on StateError catch (e) {
    refused = e.message.contains(
      Platform.isIOS ? 'NSBonjourServices' : 'android.permission.',
    );
  } finally {
    await unconfigured.dispose();
  }

  final ok = started && stopped && refused;
  return '${ok ? 'ok' : 'failed:'} $report stopped=$stopped refused=$refused';
}
