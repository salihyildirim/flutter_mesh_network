// The simulator apps test their own mesh logic with
// (package:flutter_mesh_network/testing.dart).

import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_mesh_network/testing.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_air.dart' show settle;

List<int> _key(int seed) => List.generate(32, (i) => (i * 5 + seed) % 256);

void main() {
  late MeshSimulator sim;
  final devices = <MeshNetwork>[];

  Future<MeshNetwork> device(String id,
      {MeshConfig config = const MeshConfig()}) async {
    final mesh = sim.device(config: config);
    devices.add(mesh);
    await mesh.start(userId: id, userName: id.toUpperCase());
    return mesh;
  }

  /// What [mesh] hears from others.
  List<MeshMessage> inbox(MeshNetwork mesh) {
    final heard = <MeshMessage>[];
    mesh.onMessage.listen((m) {
      if (m.senderId != mesh.userId) heard.add(m);
    });
    return heard;
  }

  setUp(() => sim = MeshSimulator());

  tearDown(() async {
    for (final d in devices) {
      await d.dispose();
    }
    devices.clear();
  });

  test('two devices in range exchange messages and know each other', () async {
    final ada = await device('ada'), bob = await device('bob');
    final atBob = inbox(bob), atAda = inbox(ada);
    sim.connect(ada, bob);
    final sent = await ada.sendText('hello');
    await settle();
    expect(atBob.single.payload, 'hello');
    expect(atBob.single.senderName, 'ADA');
    expect(ada.isAccepted(sent.id), isTrue);
    expect(bob.knownNodes.keys, ['ada']);
    expect(ada.neighborCount, 1);

    await bob.sendText('hi', targetId: 'ada');
    await settle();
    expect(atAda.single.payload, 'hi');
  });

  test(
      'a message sent with nobody in range arrives when a device comes into range',
      () async {
    final ada = await device('ada'), bob = await device('bob');
    final atBob = inbox(bob);
    final sent = await ada.sendText('anyone?');
    await settle();
    expect(ada.isAccepted(sent.id), isFalse);
    expect(ada.pendingCount, 1);
    sim.connect(ada, bob);
    await settle();
    expect(atBob.single.payload, 'anyone?');
    expect(ada.pendingCount, 0);
  });

  test(
      'devices out of range of each other are reached through the one between them',
      () async {
    final ada = await device('ada'),
        bob = await device('bob'),
        cem = await device('cem');
    final atCem = inbox(cem);
    sim.connect(ada, bob);
    sim.connect(bob, cem);
    await ada.sendText('relayed');
    await settle();
    expect(atCem.single.payload, 'relayed');
    expect(atCem.single.hopCount, 1);
  });

  test(
      'a message addressed to one device is relayed by the others but shown only to it',
      () async {
    final ada = await device('ada'),
        bob = await device('bob'),
        cem = await device('cem');
    final atBob = inbox(bob), atCem = inbox(cem);
    sim.connect(ada, bob);
    sim.connect(bob, cem);
    await ada.sendText('for cem', targetId: 'cem');
    await settle();
    expect(atCem.single.payload, 'for cem');
    expect(atBob, isEmpty);
  });

  test('devices with different network keys neither hear nor count each other',
      () async {
    final ada = await device('ada', config: MeshConfig(networkKey: _key(1)));
    final eve = await device('eve', config: MeshConfig(networkKey: _key(2)));
    final open = await device('open');
    final atEve = inbox(eve), atOpen = inbox(open);
    sim.connect(ada, eve);
    sim.connect(ada, open);
    final sent = await ada.sendText('secret');
    await settle();
    expect(atEve, isEmpty);
    expect(atOpen, isEmpty);
    expect(ada.isAccepted(sent.id), isFalse,
        reason: 'nobody of this network took it');
    expect(
        [ada.neighborCount, eve.neighborCount, open.neighborCount], [0, 0, 0],
        reason: 'another network is not a neighbour');
  });

  test('a device started after it came into range is found when it starts',
      () async {
    final ada = await device('ada');
    final late = sim.device();
    devices.add(late);
    final atLate = inbox(late);
    sim.connect(ada, late);
    await ada.sendText('early');
    await settle();
    expect(atLate, isEmpty);
    await late.start(userId: 'late', userName: 'Late');
    await settle();
    expect(atLate.single.payload, 'early');
    expect([ada.neighborCount, late.neighborCount], [1, 1],
        reason: 'each has found the other');
  });

  test('what waited through a stop goes out when the device starts in range',
      () async {
    final ada = await device('ada'), bob = await device('bob');
    final atBob = inbox(bob);
    await ada.sendText('queued'); // nobody in range
    await ada.stop();
    sim.connect(ada, bob);
    await ada.start(userId: 'ada', userName: 'Ada');
    await settle();
    expect(atBob.single.payload, 'queued');
  });

  test(
      'radio off: nothing is active, sent or received; back on, the waiting message goes out',
      () async {
    final ada = await device('ada'), bob = await device('bob');
    final atBob = inbox(bob);
    sim.connect(ada, bob);
    final changes = <List<TransportType>>[];
    ada.onActiveTransportsChanged.listen(changes.add);
    sim.setRadio(ada, on: false);
    await settle();
    expect(ada.activeTransports, isEmpty);
    expect(changes, [isEmpty]);
    await ada.sendText('queued');
    await settle();
    expect(atBob, isEmpty);

    sim.setRadio(ada, on: true);
    await settle();
    expect(changes.last, [TransportType.ble]);
    expect(atBob.single.payload, 'queued');
  });

  test('disconnect takes devices out of range; a stopped device hears nothing',
      () async {
    final ada = await device('ada'),
        bob = await device('bob'),
        cem = await device('cem');
    final atBob = inbox(bob), atCem = inbox(cem);
    sim.connect(ada, bob);
    sim.connect(ada, cem);
    sim.disconnect(ada, bob);
    await cem.stop();
    await ada.sendText('x');
    await settle();
    expect(atBob, isEmpty);
    expect(atCem, isEmpty);
  });

  testWidgets('in a widget test, devices stop and dispose on the fake clock',
      (tester) async {
    final sim = MeshSimulator();
    final ada = sim.device(), bob = sim.device();
    await ada.start(userId: 'ada', userName: 'Ada');
    await bob.start(userId: 'bob', userName: 'Bob');
    sim.connect(ada, bob);
    final atBob = <String>[];
    bob.onMessage.listen((m) => atBob.add(m.payload));
    final transports = ada.onActiveTransportsChanged.listen((_) {});
    await ada.sendText('hello');
    await tester.pump();
    expect(atBob, ['hello']);

    // Not awaited here: where one of them hangs, the test says which.
    final done = <String>[];
    transports.cancel().then((_) => done.add('cancel'));
    ada.stop().then((_) => done.add('stop'));
    await tester.pump();
    ada.dispose().then((_) => done.add('dispose ada'));
    bob.dispose().then((_) => done.add('dispose bob'));
    await tester.pump();
    expect(done, ['cancel', 'stop', 'dispose ada', 'dispose bob']);
    // The test ends without "A Timer is still pending": nothing was left.
  });

  test('misuse fails loudly', () async {
    final ada = await device('ada');
    final stranger = MeshSimulator().device();
    devices.add(stranger);
    expect(() => sim.connect(ada, ada), throwsArgumentError);
    expect(() => sim.connect(ada, stranger), throwsArgumentError);
    expect(() => sim.setRadio(stranger, on: false), throwsArgumentError);
  });
}
