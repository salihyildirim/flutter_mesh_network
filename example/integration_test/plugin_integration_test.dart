// Runs on a real device (`flutter test integration_test`), so it can
// exercise the plugin's host-side setup unlike pure Dart unit tests.

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'package:flutter_mesh_network/flutter_mesh_network.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('MeshNetwork is idle before start', (WidgetTester tester) async {
    final mesh = MeshNetwork();

    expect(mesh.isRunning, false);
    expect(mesh.activeTransports, isEmpty);
    expect(mesh.onlineNodeCount, 0);
  });
}
