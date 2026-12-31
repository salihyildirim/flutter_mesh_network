import 'package:flutter/material.dart';
import 'package:flutter_mesh_network_example/main.dart';
import 'package:flutter_test/flutter_test.dart';

/// Waits until [what] is on the screen. The mesh asks the platform, which
/// answers in real time: pump()'s fake clock alone never gets there.
Future<void> shown(WidgetTester tester, Finder what) async {
  for (var i = 0; i < 500 && what.evaluate().isEmpty; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 20));
  }
  expect(what, findsOneWidget);
  await tester.pumpAndSettle(); // animations: buttons are where they stay
}

void main() {
  // One test: a platform call left unanswered when a test ends would keep
  // the Bluetooth plugin's queue blocked for the next one.
  //
  // A test has no Bluetooth: the mesh runs without a radio, which is what
  // the app shows on a phone whose Bluetooth is off.
  testWidgets(
      'idle at first; play starts the mesh, send shows the message, '
      'stop ends it', (WidgetTester tester) async {
    await tester.pumpWidget(const ExampleApp());
    expect(find.byType(ExampleApp), findsOneWidget);
    expect(find.text('Mesh offline'), findsOneWidget);
    expect(find.text('No messages yet'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.play_arrow));
    await shown(tester, find.textContaining('no radio is up'));
    expect(find.textContaining('0 in range'), findsOneWidget);

    await tester.tap(find.byIcon(Icons.send));
    await shown(tester, find.textContaining('Hello from'));
    expect(find.text('me · waiting for a phone in range'), findsOneWidget);
    await shown(tester, find.text('Sent · 0 in range, 1 waiting'));

    await tester.tap(find.byIcon(Icons.stop));
    await shown(tester, find.text('Mesh offline'));
  });
}
