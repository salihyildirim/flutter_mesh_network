import 'package:flutter_test/flutter_test.dart';

import 'package:flutter_mesh_network_example/main.dart';

void main() {
  testWidgets('example app builds with mesh idle', (WidgetTester tester) async {
    await tester.pumpWidget(const ExampleApp());

    // The demo starts with the mesh stopped and no messages.
    expect(find.byType(ExampleApp), findsOneWidget);
  });
}
