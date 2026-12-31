// Starting, stopping and disposing while messages are on their way: what a
// radio has acknowledged must not be lost, and nothing may hang.

import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_air.dart';

/// A radio that takes its time to stop, as Bluetooth does while it closes
/// its links: until then it still takes what peers write to it.
class _SlowStopRadio extends FakeRadio {
  _SlowStopRadio(super.air, super.config);

  Completer<void>? stopGate;

  @override
  Future<void> stop() async {
    await stopGate?.future;
    await super.stop();
  }

  @override
  Future<void> dispose() async {
    await stopGate?.future;
    await super.dispose();
  }
}

/// A store whose reads and writes can be made to wait.
class _SlowStore extends MemoryMeshStore {
  Completer<void>? insertGate;
  Completer<void>? readGate;

  @override
  Future<bool> insertMessage(MeshMessage message) async {
    await insertGate?.future;
    return super.insertMessage(message);
  }

  @override
  Future<List<MeshNode>> getAllNodes() async {
    await readGate?.future;
    return super.getAllNodes();
  }
}

void main() {
  const config = MeshConfig();
  late FakeAir air;
  late Node a;

  setUp(() async {
    air = FakeAir();
    a = Node(air, 'a');
    addTearDown(a.mesh.dispose);
    await a.start();
  });

  /// A device `b` on [radio] and [store], with what it reports.
  (MeshNetwork, List<MeshMessage>) device(FakeRadio radio, {MeshStore? store}) {
    final mesh =
        MeshNetwork.custom(config: config, transports: [radio], store: store);
    addTearDown(mesh.dispose);
    final heard = <MeshMessage>[];
    mesh.onMessage.listen(heard.add);
    return (mesh, heard);
  }

  /// Opens [gate] when the test ends, also when an expectation failed
  /// before the test did: nothing waits on it for ever.
  Completer<void> opened(Completer<void> gate) {
    addTearDown(() {
      if (!gate.isCompleted) gate.complete();
    });
    return gate;
  }

  for (final (how, close) in [
    ('stop()', (MeshNetwork m) => m.stop()),
    ('dispose()', (MeshNetwork m) => m.dispose()),
  ]) {
    test('what a radio takes while $how closes it is not lost', () async {
      final radio = _SlowStopRadio(air, config);
      final (b, heard) = device(radio);
      await b.start(userId: 'b', userName: 'B');
      air.link(a.radio, radio);

      final gate = radio.stopGate = opened(Completer<void>());
      final closed = close(b);
      await settle(); // b is closing; its radio still answers
      final sos = await a.mesh.sendSos();
      await settle();
      expect(a.mesh.isAccepted(sos.id), isTrue, reason: "b's radio took it");
      expect([for (final m in heard) m.type], [MessageType.sos],
          reason: 'what was taken is reported');
      gate.complete();
      await closed;
      expect(b.knownNodes['a']?.status, NodeStatus.sos);
    });
  }

  test('a message being stored while the mesh stops is still reported',
      () async {
    final store = _SlowStore();
    final radio = FakeRadio(air, config);
    final (b, heard) = device(radio, store: store);
    await b.start(userId: 'b', userName: 'B');
    air.link(a.radio, radio);

    final gate = store.insertGate = opened(Completer<void>());
    await a.mesh.sendSos();
    await settle(); // b is writing it to its store
    final stopped = b.stop();
    await settle();
    store.insertGate = null;
    gate.complete();
    await stopped;
    await settle();
    expect([for (final m in heard) m.type], [MessageType.sos]);
    expect(b.knownNodes['a']?.status, NodeStatus.sos);
    expect(b.isRunning, isFalse);
  });

  test('dispose completes although a listener is paused', () async {
    final (b, _) = device(FakeRadio(air, config));
    await b.start(userId: 'b', userName: 'B');
    final paused = [
      b.onMessage.listen((_) {}),
      b.onMessageAccepted.listen((_) {}),
      b.onNodeChanged.listen((_) {}),
      b.onActiveTransportsChanged.listen((_) {}),
    ];
    for (final s in paused) {
      s.pause();
    }
    await b.dispose().timeout(const Duration(seconds: 2));
    expect(b.isRunning, isFalse);
  });

  test(
      'what arrives while the store is still being read does not replace what is stored',
      () async {
    final h = Node(air, 'h');
    addTearDown(h.mesh.dispose);
    await h.start();
    air.link(a.radio, h.radio);
    await a.mesh.cancelSos(); // an earlier cancellation…
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await a.mesh.sendSos(latitude: 3, longitude: 3); // …and the SOS after it
    await settle();
    final frames = [
      for (final f in a.radio.frames)
        Uint8List.sublistView(f, Frame.headerLength)
    ];

    final store = _SlowStore();
    final before = FakeRadio(air, config);
    final (killed, _) = device(before, store: store);
    await killed.start(userId: 'b', userName: 'B');
    before.hear(frames[1]); // b knows the SOS only
    await settle();
    expect(killed.knownNodes['a']?.status, NodeStatus.sos);
    await killed.stop();

    // The app starts again; the old cancellation arrives while the store
    // is still being read.
    final radio = FakeRadio(air, config);
    final (b, _) = device(radio, store: store);
    final gate = store.readGate = opened(Completer<void>());
    final started = b.start(userId: 'b', userName: 'B');
    await settle();
    radio.hear(frames[0]);
    await settle();
    store.readGate = null;
    gate.complete();
    await started;
    await settle();
    final node = b.knownNodes['a']!;
    expect(node.status, NodeStatus.sos);
    expect((node.latitude, node.longitude), (3.0, 3.0));
  });
}
