import 'dart:async';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_mesh_network/src/transport/transport_selector.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_air.dart';

List<int> key([int seed = 1]) => List.generate(32, (i) => (i * 7 + seed) % 256);

void main() {
  late FakeAir air;
  final nodes = <Node>[];

  Future<List<Node>> network(List<String> ids,
      {MeshConfig config = const MeshConfig()}) async {
    final created = [for (final id in ids) Node(air, id, config: config)];
    nodes.addAll(created);
    for (final n in created) {
      await n.start();
    }
    return created;
  }

  void chain(List<Node> ns) {
    for (var i = 0; i + 1 < ns.length; i++) {
      air.link(ns[i].radio, ns[i + 1].radio);
    }
  }

  setUp(() => air = FakeAir());

  tearDown(() async {
    for (final n in nodes) {
      await n.mesh.dispose();
    }
    nodes.clear();
  });

  group('flooding', () {
    test('a message crosses a chain of relays once per node', () async {
      final ns = await network(['a', 'b', 'c', 'd']);
      chain(ns);
      await ns[0].mesh.sendText('merhaba');
      await settle();
      for (final n in ns.skip(1)) {
        expect(n.received.single.payload, 'merhaba', reason: n.id);
      }
      expect(ns[3].received.single.hopCount, 2);
      expect(ns[3].received.single.visitedNodes, ['a', 'b', 'c']);
      expect(ns[0].received, isEmpty,
          reason: 'the echo of an own message is dropped');
    });

    test('copies arriving over several paths are delivered once', () async {
      final ns = await network(['a', 'b', 'c', 'd']);
      for (var i = 0; i < ns.length; i++) {
        for (var j = i + 1; j < ns.length; j++) {
          air.link(ns[i].radio, ns[j].radio);
        }
      }
      await ns[0].mesh.sendText('tek');
      await settle();
      for (final n in ns.skip(1)) {
        expect(n.received, hasLength(1), reason: n.id);
      }
    });

    test('relays never send a message back to the nodes it came through',
        () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      await ns[0].mesh.sendText('x');
      await settle();
      expect(ns[1].radio.broadcasts, 1, reason: 'b tries once…');
      expect(ns[1].radio.frames, isEmpty,
          reason: '…and writes nothing: a already has it');
      expect(ns[0].received, isEmpty);
    });

    test('a relay stops at its own hop limit', () async {
      final ns = await network(['a', 'b', 'c', 'd'],
          config: const MeshConfig(maxHops: 1));
      chain(ns);
      await ns[0].mesh.sendText('yakın');
      await settle();
      expect(ns[1].received, hasLength(1));
      expect(ns[2].received, hasLength(1), reason: 'relayed once by b');
      expect(ns[3].received, isEmpty, reason: 'c may not relay again');
    });

    test(
        'a node with a smaller hop limit still receives; it just stops relaying',
        () async {
      final far = Node(air, 'd', config: const MeshConfig(maxHops: 1));
      nodes.add(far);
      await far.start();
      final ns = await network(['a', 'b', 'c']);
      chain([...ns, far]);
      await ns[0].mesh.sendText('uzak', targetId: 'd');
      await settle();
      expect(far.received.single.hopCount, 2);
    });

    test('directed messages are relayed but only the target reports them',
        () async {
      final ns = await network(['a', 'b', 'c']);
      chain(ns);
      await ns[0].mesh.sendText('sana', targetId: 'c');
      await settle();
      expect(ns[1].received, isEmpty, reason: 'b relays without reporting');
      expect(ns[2].received.single.targetId, 'c');
    });
  });

  group('store and forward', () {
    test('a message sent with nobody in range goes out when a peer appears',
        () async {
      final ns = await network(['a', 'b']);
      await ns[0].mesh.sendSos(latitude: 39.9, longitude: 32.8);
      expect(ns[0].mesh.pendingCount, 1);
      expect(ns[0].radio.urgent, isTrue,
          reason: 'discovery hunts while something waits');

      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio);
      await settle();
      expect(ns[1].received.single.type, MessageType.sos);
      expect(ns[0].mesh.pendingCount, 0);
      expect(ns[0].radio.urgent, isFalse);
    });

    test('a relay with nobody further keeps the message for later', () async {
      final ns = await network(['a', 'b', 'c']);
      air.link(ns[0].radio, ns[1].radio);
      await ns[0].mesh.sendText('ilet');
      await settle();
      expect(ns[1].mesh.pendingCount, 0, reason: "not b's own message");
      air.link(ns[1].radio, ns[2].radio);
      ns[1].radio.sight(ns[2].radio);
      await settle();
      expect(ns[2].received.single.payload, 'ilet');
    });

    test('a delivered message is still offered to peers that appear later',
        () async {
      final ns = await network(['a', 'b', 'c']);
      air.link(ns[0].radio, ns[1].radio);
      await ns[0].mesh.sendText('herkese');
      await settle();
      expect(ns[1].received, hasLength(1));
      expect(ns[0].mesh.pendingCount, 0, reason: 'reached someone');

      await Future<void>.delayed(
          const Duration(milliseconds: 2100)); // sighting flush gap
      air.link(ns[0].radio, ns[2].radio);
      ns[0].radio.sight(ns[2].radio);
      await settle();
      expect(ns[2].received.single.payload, 'herkese');
      expect(ns[1].received, hasLength(1), reason: 'b is not written to again');
    });

    test('a peer that appears later gets every live message, however many',
        () async {
      var now = DateTime(2026, 1, 1, 12);
      final ns = [
        for (final id in ['a', 'b', 'c']) Node(air, id, clock: () => now)
      ];
      nodes.addAll(ns);
      for (final n in ns) {
        await n.start();
      }
      air.link(ns[0].radio, ns[1].radio);
      await ns[0].mesh.sendCommand('alarm', priority: MessagePriority.critical);
      final sent = {'alarm'};
      for (var i = 0; i < 90; i++) {
        sent.add((await ns[0].mesh.sendText('m$i')).payload);
      }
      await settle();
      expect(ns[1].received, hasLength(91));

      // Everything is delivered already when c comes into range.
      air.link(ns[0].radio, ns[2].radio);
      for (var round = 0; round < 4; round++) {
        now = now.add(const Duration(seconds: 3)); // past the flush gap
        ns[0].radio.sight(ns[2].radio);
        await settle();
        expect(ns[2].received.first.payload, 'alarm',
            reason: 'the most urgent still goes first');
      }
      expect({for (final m in ns[2].received) m.payload}, sent,
          reason: 'what a round has no room for takes its turn in the next');
      expect(ns[0].radio.frames, hasLength(2 * 91),
          reason: 'once to each phone: offering again costs no air time');
    });

    test('a full queue drops what helps least, never the alarm', () async {
      var now = DateTime(2026, 1, 1, 12);
      final ns = [
        for (final id in ['a', 'b']) Node(air, id, clock: () => now)
      ];
      nodes.addAll(ns);
      for (final n in ns) {
        await n.start();
      }
      await ns[0].mesh.sendCommand('alarm', priority: MessagePriority.critical);
      await ns[0].mesh.sendCommand('chatter', priority: MessagePriority.low);
      for (var i = 0; i < 500; i++) {
        await ns[0].mesh.sendText('m$i');
      }
      expect(ns[0].mesh.pendingCount, 500, reason: 'two had to go');

      air.link(ns[0].radio, ns[1].radio);
      for (var round = 0; round < 30 && ns[1].received.length < 500; round++) {
        now = now.add(const Duration(seconds: 3)); // past the flush gap
        ns[0].radio.sight(ns[1].radio);
        await settle();
      }
      final got = {for (final m in ns[1].received) m.payload};
      expect(got, hasLength(500));
      expect(got, contains('alarm'));
      expect(got, isNot(contains('chatter')),
          reason: 'low priority goes before anything else');
      expect(ns[1].received.first.payload, 'alarm');
    });

    test(
        'an alarm a phone has already taken is still the first thing a newcomer gets',
        () async {
      var now = DateTime(2026, 1, 1, 12);
      final ns = [
        for (final id in ['a', 'b', 'c']) Node(air, id, clock: () => now)
      ];
      nodes.addAll(ns);
      for (final n in ns) {
        await n.start();
      }
      air.link(ns[0].radio, ns[1].radio);
      await ns[1].mesh.sendSos(); // a takes it
      for (var i = 0; i < 45; i++) {
        await ns[0].mesh.sendText('m$i'); // b carries them for whoever comes
      }
      await settle();
      expect(ns[1].received, hasLength(45));

      air.link(ns[1].radio, ns[2].radio);
      now = now.add(const Duration(seconds: 3)); // past the flush gap
      ns[1].radio.sight(ns[2].radio);
      await settle();
      expect(ns[2].received.first.type, MessageType.sos,
          reason: 'urgency comes before who has it already');
    });

    test('a full queue keeps a live alarm, whoever has taken it already',
        () async {
      var now = DateTime(2026, 1, 1, 12);
      final ns = [
        for (final id in ['a', 'b', 'c']) Node(air, id, clock: () => now)
      ];
      nodes.addAll(ns);
      for (final n in ns) {
        await n.start();
      }
      air.link(ns[0].radio, ns[1].radio);
      final sos = await ns[1].mesh.sendSos(); // a takes it
      for (var i = 0; i < 500; i++) {
        await ns[0].mesh.sendText('m$i');
      }
      await settle();
      expect(ns[1].received, hasLength(500));
      expect(ns[1].mesh.isAccepted(sos.id), isTrue,
          reason: 'still carried: a routine message made room');

      air.link(ns[1].radio, ns[2].radio);
      now = now.add(const Duration(seconds: 3)); // past the flush gap
      ns[1].radio.sight(ns[2].radio);
      await settle();
      expect(ns[2].received.first.type, MessageType.sos);
    });

    test('what a phone only carries for others is not waiting on it', () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      await ns[0].mesh.sendText('x');
      await settle();
      expect(ns[1].received, hasLength(1));
      expect(ns[1].mesh.pendingCount, 0, reason: 'b sent nothing');
      expect(ns[1].radio.urgent, isFalse,
          reason: 'a has it: nothing to hunt for');
    });

    test('a clock that was set back does not hold deliveries back', () async {
      var now = DateTime(2026, 1, 1, 12);
      final ns = [
        for (final id in ['a', 'b', 'c']) Node(air, id, clock: () => now)
      ];
      nodes.addAll(ns);
      for (final n in ns) {
        await n.start();
      }
      await ns[0].mesh.sendText('x'); // nobody in range: queued
      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio);
      await settle();
      expect(ns[1].received, hasLength(1));

      now = now.subtract(const Duration(minutes: 20)); // the clock is put right
      air.link(ns[0].radio, ns[2].radio);
      ns[0].radio.sight(ns[2].radio);
      await settle();
      expect(ns[2].received, hasLength(1));
    });

    test('a message that expires while a round is under way is not sent',
        () async {
      var now = DateTime(2026, 1, 1, 12);
      final ns = [
        for (final id in ['a', 'b']) Node(air, id, clock: () => now)
      ];
      nodes.addAll(ns);
      for (final n in ns) {
        await n.start();
      }
      final accepted = <String>[];
      ns[0].mesh.onMessageAccepted.listen((m) => accepted.add(m.payload));
      await ns[0].mesh.sendText('lasting');
      await ns[0].mesh.sendCommand('brief',
          priority: MessagePriority.low, ttl: const Duration(seconds: 1));
      final gate = ns[0].radio.gate = Completer<void>();
      air.link(ns[0].radio, ns[1].radio);
      ns[0]
          .radio
          .sight(ns[1].radio); // the round starts; its first write stalls
      await settle();
      now = now.add(const Duration(seconds: 5)); // "brief" is over
      ns[0].radio.gate = null;
      gate.complete();
      await settle();
      expect([for (final m in ns[1].received) m.payload], ['lasting']);
      expect(accepted, ['lasting'],
          reason: 'nobody is told that an expired message was taken');
    });

    test('reporting the battery often does not hold the retries back', () {
      fakeAsync((async) {
        final a = Node(air, 'a');
        final b = Node(air, 'b');
        a.start();
        b.start();
        async.flushMicrotasks();
        a.mesh.sendText('waiting'); // nobody in range
        async.flushMicrotasks();
        air.link(a.radio, b.radio); // in range, and no sighting says so
        for (var i = 0; i < 6; i++) {
          a.mesh.setBatteryLevel(0.8); // an app that reports it every 10 s
          async.elapse(const Duration(seconds: 10));
        }
        expect([for (final m in b.received) m.payload], ['waiting']);

        a.mesh.dispose();
        b.mesh.dispose();
        async.flushMicrotasks();
      });
    });

    test('a live alarm is reported once, however much arrives after it',
        () async {
      // A store that keeps nothing: only the ids remembered in memory (8192)
      // and the queue stand between a second copy and the app.
      final ns = await network(['a']);
      final radio = FakeRadio(air, const MeshConfig());
      final b = MeshNetwork.custom(
          config: const MeshConfig(),
          transports: [radio],
          store: _ForgetfulStore());
      addTearDown(b.dispose);
      final heard = <MeshMessage>[];
      b.onMessage.listen(heard.add);
      await b.start(userId: 'b', userName: 'B');
      air.link(ns[0].radio, radio);
      final sos = await ns[0].mesh.sendSos();
      await settle();
      final copy =
          Uint8List.sublistView(ns[0].radio.frames.single, Frame.headerLength);
      air.unlink(ns[0].radio, radio);

      // Newer than the alarm: of the ids remembered, the oldest go first.
      final now = DateTime.now();
      final codec = MeshCodec(const MeshConfig());
      for (var i = 0; i < 8300; i++) {
        radio.hear(Uint8List.sublistView(
            codec.encode(MeshMessage(
              id: 'beacon$i',
              senderId: 'c',
              senderName: 'C',
              type: MessageType.beacon,
              priority: MessagePriority.low,
              payload: '',
              latitude: 1,
              longitude: 1,
              maxHops: 3,
              createdAt: now,
              expiresAt: now.add(const Duration(minutes: 10)),
              visitedNodes: const ['c'],
            )),
            Frame.headerLength));
        if (i % 500 == 0) await settle();
      }
      await settle();
      radio.hear(copy); // the alarm comes round again
      await settle();
      expect(heard.where((m) => m.id == sos.id), hasLength(1));
    });

    test('a peer sighted right after another is served when the flush gap ends',
        () async {
      final ns = await network(['a', 'b', 'c']);
      await ns[0]
          .mesh
          .sendSos(latitude: 1, longitude: 2); // nobody in range: queued
      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio); // flushes now
      await settle();
      expect(ns[1].received, hasLength(1));

      air.link(ns[0].radio, ns[2].radio);
      ns[0].radio.sight(ns[2].radio); // inside the gap: coalesced, not dropped
      await settle();
      expect(ns[2].received, isEmpty,
          reason: 'the gap still holds back a broadcast storm');
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      await settle();
      expect(ns[2].received.single.type, MessageType.sos,
          reason: 'one flush when the gap ends');
      expect(ns[1].received, hasLength(1), reason: 'b is not written to again');
    });

    test('a peer that appears during a slow flush gets another round',
        () async {
      final ns = await network(['a', 'b', 'c']);
      await ns[0].mesh.sendSos(latitude: 1, longitude: 2);
      final gate = ns[0].radio.gate = Completer<void>();
      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio); // flush starts; its write to b stalls
      await settle();
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      air.link(ns[0].radio, ns[2].radio);
      ns[0]
          .radio
          .sight(ns[2].radio); // arrives while the flush is still writing
      ns[0].radio.gate = null;
      gate.complete();
      await settle();
      expect(ns[1].received, hasLength(1));
      expect(ns[2].received.single.type, MessageType.sos,
          reason: 'c missed the first round: the flush runs once more');
    });

    test(
        'a waiting message goes out at the next retry: sooner in an emergency, later on a low battery',
        () {
      fakeAsync((async) {
        final a = Node(air, 'a');
        final b = Node(air, 'b');
        a.start();
        b.start();
        async.flushMicrotasks();

        void sendOutOfRange(String text) {
          air.unlink(a.radio, b.radio);
          a.mesh.sendText(text);
          async.flushMicrotasks();
          air.link(a.radio, b.radio); // in range again, and no sighting says so
        }

        bool got(String text) => b.received.any((m) => m.payload == text);

        sendOutOfRange('balanced');
        async.elapse(const Duration(seconds: 29));
        expect(got('balanced'), isFalse);
        async.elapse(const Duration(seconds: 1));
        expect(got('balanced'), isTrue);

        a.mesh.setStrategy(TransportStrategy.emergency);
        sendOutOfRange('emergency');
        async.elapse(const Duration(seconds: 10));
        expect(got('emergency'), isTrue);

        a.mesh.setBatteryLevel(0.1);
        sendOutOfRange('low battery');
        async.elapse(const Duration(seconds: 119));
        expect(got('low battery'), isFalse);
        async.elapse(const Duration(seconds: 1));
        expect(got('low battery'), isTrue);

        a.mesh.dispose();
        b.mesh.dispose();
        async.flushMicrotasks();
      });
    });

    test('waiting messages are retried after a stop and start too', () {
      fakeAsync((async) {
        final a = Node(air, 'a');
        final b = Node(air, 'b');
        a.start();
        b.start();
        async.flushMicrotasks();
        a.mesh.stop();
        async.flushMicrotasks();
        a.start();
        async.flushMicrotasks();

        a.mesh.sendText('later');
        async.flushMicrotasks();
        air.link(a.radio, b.radio); // in range, and no sighting says so
        async.elapse(const Duration(seconds: 30));
        expect([for (final m in b.received) m.payload], ['later']);

        a.mesh.dispose();
        b.mesh.dispose();
        async.flushMicrotasks();
      });
    });

    test('live messages survive stop and start', () async {
      final ns = await network(['a', 'b']);
      await ns[0].mesh.sendSos(latitude: 1, longitude: 2);
      await ns[0].mesh.stop();
      await ns[0].start();
      expect(ns[0].mesh.pendingCount, 1, reason: 'restored from the store');
      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio);
      await settle();
      expect(ns[1].received.single.type, MessageType.sos);
    });
  });

  group('network key', () {
    test('only devices with the same key take part', () async {
      final team =
          await network(['a', 'b'], config: MeshConfig(networkKey: key()));
      final outsider =
          await network(['x'], config: MeshConfig(networkKey: key(2)));
      final open = await network(['y']);
      air
        ..link(team[0].radio, team[1].radio)
        ..link(team[0].radio, outsider[0].radio)
        ..link(team[0].radio, open[0].radio);
      await team[0].mesh.sendText('gizli');
      await settle();
      expect(team[1].received.single.payload, 'gizli');
      expect(outsider[0].received, isEmpty);
      expect(open[0].received, isEmpty);
      expect(team[0].mesh.isSealed, isTrue);

      await open[0].mesh.sendText('sahte');
      await settle();
      expect(team[0].received, isEmpty,
          reason: 'unsealed messages are not accepted');
    });

    test(
        'clocks: devices further apart than maxClockSkew do not hear each other',
        () async {
      Future<Node> device(String id, Duration off, Duration skew) async {
        final n = Node(air, id,
            config: MeshConfig(maxClockSkew: skew),
            clock: () => DateTime.now().add(off));
        nodes.add(n);
        await n.start();
        return n;
      }

      // Two hours apart, one tolerated: each side sees the other's messages as
      // too far in the future (or, the other way, still fresh enough).
      final a = await device('a', Duration.zero, const Duration(hours: 1));
      final late = await device(
          'b', const Duration(hours: -2), const Duration(hours: 1));
      air.link(a.radio, late.radio);
      await a.mesh.sendCommand('ileri');
      await settle();
      expect(late.received, isEmpty,
          reason: 'created 2 h in the future by its clock');

      // With a wider tolerance the same pair talks (the app judges the time).
      final c = await device('c', Duration.zero, const Duration(hours: 48));
      final d = await device(
          'd', const Duration(hours: -20), const Duration(hours: 48));
      air.link(c.radio, d.radio);
      await c.mesh.sendCommand('ileri');
      await d.mesh.sendCommand('geri');
      await settle();
      expect(d.received.single.payload, 'ileri');
      expect(c.received.single.payload, 'geri');
      expect(
          c.received.single.createdAt
              .isBefore(DateTime.now().subtract(const Duration(hours: 19))),
          isTrue,
          reason: 'dated by the sender\'s clock');
    });

    test('a wrong key length is refused when the network is created', () {
      expect(
          () => MeshNetwork.custom(
              config: MeshConfig(networkKey: key().sublist(0, 16)),
              transports: []),
          throwsArgumentError);
    });
  });

  group('nodes', () {
    test('a sighting counts as a neighbour; a message names the node',
        () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      ns[1].radio.sight(ns[0].radio);
      await settle();
      expect(ns[1].mesh.neighborCount, 1);
      expect(ns[1].mesh.knownNodes, isEmpty,
          reason: 'a token alone has no name');

      await ns[0].mesh.broadcastLocation(latitude: 41.0, longitude: 29.0);
      await settle();
      final a = ns[1].mesh.knownNodes['a']!;
      expect([a.name, a.latitude, a.longitude], ['User a', 41.0, 29.0]);

      ns[1].radio.sight(ns[0].radio, rssi: -42);
      await settle();
      expect(ns[1].mesh.knownNodes['a']!.signalStrength, -42,
          reason: 'later sightings of the token update the named node');
      expect(ns[1].mesh.neighborCount, 1,
          reason: 'token and owner are one neighbour');
    });

    test(
        'background chatter (low priority) does not keep the radio hunting; anything else does',
        () async {
      final ns =
          await network(['a']); // nobody in range: nothing is ever delivered
      await ns[0]
          .mesh
          .sendCommand('buradayım', priority: MessagePriority.low, maxHops: 1);
      await settle();
      expect(ns[0].radio.urgent, isFalse,
          reason: 'low priority waits for an ordinary scan window');
      await ns[0]
          .mesh
          .sendCommand('TAHLİYE', priority: MessagePriority.critical);
      await settle();
      expect(ns[0].radio.urgent, isTrue);
    });

    test(
        'sendCommand refuses a hop limit below 1 and a non-positive life; caps the life',
        () async {
      final ns = await network(['a']);
      expect(
          () => ns[0].mesh.sendCommand('x', maxHops: 0), throwsArgumentError);
      expect(() => ns[0].mesh.sendCommand('x', ttl: Duration.zero),
          throwsArgumentError);
      final m = await ns[0].mesh.sendCommand('x', ttl: const Duration(days: 9));
      expect(
          m.expiresAt.difference(m.createdAt), const MeshConfig().commandTtl);
    });

    test(
        'a phone sighted before its first message counts as sighted once the message names it',
        () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      ns[1].radio.sight(ns[0].radio,
          rssi: -50); // b sees a's token; who it is, nobody knows yet
      await settle();
      expect(ns[1].mesh.knownNodes['a'], isNull);
      await ns[0].mesh.sendText('ilk');
      await settle();
      expect(ns[1].mesh.knownNodes['a']!.lastSighted, isNotNull,
          reason:
              'the earlier sighting was this phone (seen on two real Android stacks)');
      expect(ns[1].mesh.neighborCount, 1);
    });

    test(
        'a link is contact without a signal reading: lastSighted moves, signalAt does not',
        () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      await ns[0].mesh.sendText('tanış');
      await settle();
      ns[1].radio.sight(ns[0].radio, rssi: -48); // advertisement: measured
      await settle();
      final measured = ns[1].mesh.knownNodes['a']!;
      expect([measured.signalStrength, measured.signalAt],
          [-48, measured.lastSighted]);

      await Future<void>.delayed(const Duration(milliseconds: 5));
      ns[1]
          .radio
          .sight(ns[0].radio, rssi: null); // a held link: present, not measured
      await settle();
      final linked = ns[1].mesh.knownNodes['a']!;
      expect(linked.lastSighted!.isAfter(measured.lastSighted!), isTrue);
      expect(linked.signalAt, measured.signalAt,
          reason: 'the -48 dBm is as old as it was');
      expect(linked.signalStrength, -48);
    });

    test(
        'a sender heard only through a relay is recognised when it comes into range',
        () async {
      final ns = await network(['a', 'b', 'c']);
      chain(ns); // a — b — c: c hears a only through b
      await ns[0].mesh.sendText('uzaktan');
      await settle();
      final heard = ns[2].mesh.knownNodes['a']!;
      expect(heard.lastSighted, isNull,
          reason: 'a relayed message is not radio contact');

      ns[2].radio.sight(ns[0].radio, rssi: -77); // a walks up to c
      await settle();
      final a = ns[2].mesh.knownNodes['a']!;
      expect(a.signalStrength, -77);
      expect(a.lastSighted, isNotNull);
      expect(ns[2].mesh.neighborCount, 1,
          reason: 'counted under its owner, once');

      await ns[0].mesh.sendText('yine');
      await settle();
      expect(ns[2].mesh.knownNodes['a']!.lastSighted, a.lastSighted,
          reason: 'a later message keeps the last radio contact');
    });

    test('an SOS stays until it is cancelled', () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      await ns[0].mesh.sendSos(latitude: 39.9, longitude: 32.8);
      expect(ns[0].mesh.strategy, TransportStrategy.emergency);
      await settle();
      expect(ns[1].mesh.knownNodes['a']!.status, NodeStatus.sos);

      await ns[0].mesh.broadcastLocation(latitude: 39.91, longitude: 32.81);
      await settle();
      expect(ns[1].mesh.knownNodes['a']!.status, NodeStatus.sos,
          reason: 'routine traffic does not clear a distress marker');

      await ns[0].mesh.cancelSos();
      await settle();
      expect(ns[1].mesh.knownNodes['a']!.status, NodeStatus.active);
      expect(ns[0].mesh.strategy, TransportStrategy.balanced);
    });

    test(
        'an SOS goes out without a position (no GPS fix indoors), and keeps a known one',
        () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      await ns[0].mesh.broadcastLocation(latitude: 39.9, longitude: 32.8);
      await settle();
      await ns[0].mesh.sendSos();
      await settle();
      final sos = ns[1].received.last;
      expect(sos.type, MessageType.sos);
      expect(sos.latitude, isNull);
      final node = ns[1].mesh.knownNodes['a']!;
      expect(node.status, NodeStatus.sos);
      expect((node.latitude, node.longitude), (39.9, 32.8),
          reason:
              'the last position the node sent is still the best one known');
    });

    test('a late copy of an old SOS does not undo its newer cancellation',
        () async {
      final ns = await network(['a', 'b']);
      await ns[0].mesh.sendSos(latitude: 1, longitude: 1);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await ns[0].mesh.cancelSos();
      // Nobody in range: both wait. When b appears the newer cancel goes
      // first and the old SOS after it.
      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio);
      await settle();
      expect(ns[1].received.map((m) => m.type).toList(),
          [MessageType.sosCancel, MessageType.sos]);
      expect(ns[1].mesh.knownNodes['a']!.status, NodeStatus.active);
    });

    test('what arrives late after an app restart does not undo a newer SOS',
        () async {
      final ns = await network(['a', 'h']);
      chain(ns);
      await ns[0].mesh.sendSos(latitude: 1, longitude: 1);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await ns[0].mesh.cancelSos();
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await ns[0].mesh.sendSos(latitude: 3, longitude: 3);
      await settle();
      final frames = [
        for (final f in ns[0].radio.frames)
          Uint8List.sublistView(f, Frame.headerLength)
      ];

      // b hears the newest SOS only; then its app is killed and started
      // again: nothing but the store survives.
      final store = MemoryMeshStore();
      Future<(MeshNetwork, FakeRadio)> launch() async {
        final radio = FakeRadio(air, const MeshConfig());
        final mesh = MeshNetwork.custom(
            config: const MeshConfig(), transports: [radio], store: store);
        addTearDown(mesh.dispose);
        await mesh.start(userId: 'b', userName: 'B');
        return (mesh, radio);
      }

      final (killed, before) = await launch();
      before.hear(frames[2]);
      await settle();
      await killed.stop();

      final (b, radio) = await launch();
      radio.hear(frames[1]); // the cancellation from before that SOS
      await settle();
      radio.hear(frames[0]); // and the first SOS
      await settle();
      final a = b.knownNodes['a']!;
      expect(a.status, NodeStatus.sos);
      expect((a.latitude, a.longitude), (3.0, 3.0));
    });

    test('a position that arrives late does not replace a newer one', () async {
      final ns = await network(['a', 'b', 'c']);
      air.link(ns[0].radio, ns[1].radio);
      await ns[0].mesh.broadcastLocation(latitude: 1, longitude: 1);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await ns[0].mesh.broadcastLocation(latitude: 2, longitude: 2);
      await settle();
      // c hears the two the other way round, as it would over two paths.
      for (final frame in ns[0].radio.frames.reversed) {
        ns[2].radio.hear(Uint8List.sublistView(frame, Frame.headerLength));
      }
      await settle();
      expect(ns[2].received, hasLength(2));
      final a = ns[2].mesh.knownNodes['a']!;
      expect((a.latitude, a.longitude), (2.0, 2.0));
    });

    test('a phone that appears later is told the newest position, and only it',
        () async {
      var now = DateTime(2026, 1, 1, 12);
      final ns = [
        for (final id in ['a', 'b', 'c', 'd']) Node(air, id, clock: () => now)
      ];
      nodes.addAll(ns);
      for (final n in ns) {
        await n.start();
      }
      air.link(ns[0].radio, ns[1].radio);
      for (var i = 1; i <= 5; i++) {
        await ns[0]
            .mesh
            .broadcastLocation(latitude: i.toDouble(), longitude: 30);
        now = now.add(const Duration(seconds: 30));
      }
      await settle();
      expect(ns[1].mesh.knownNodes['a']!.latitude, 5);

      // c meets a itself, d meets b, which relays for a.
      air.link(ns[0].radio, ns[2].radio);
      air.link(ns[1].radio, ns[3].radio);
      now = now.add(const Duration(seconds: 3)); // past the flush gap
      ns[0].radio.sight(ns[2].radio);
      ns[1].radio.sight(ns[3].radio);
      await settle();
      for (final late in [ns[2], ns[3]]) {
        expect(late.received.single.latitude, 5,
            reason: 'a position is news until the next one');
        expect(late.mesh.knownNodes['a']!.latitude, 5);
      }
    });

    test(
        'a new position goes out even when the clock was set back since the last',
        () async {
      var now = DateTime(2026, 1, 1, 12);
      final ns = [
        for (final id in ['a', 'b']) Node(air, id, clock: () => now)
      ];
      nodes.addAll(ns);
      for (final n in ns) {
        await n.start();
      }
      await ns[0].mesh.broadcastLocation(latitude: 1, longitude: 30);
      now = now.subtract(const Duration(minutes: 5));
      await ns[0].mesh.broadcastLocation(latitude: 2, longitude: 30);
      expect(ns[0].mesh.pendingCount, 1);

      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio);
      await settle();
      expect(ns[1].received.single.latitude, 2);
    });

    test('only the newest beacon waits for the next phone, after a restart too',
        () async {
      final ns = await network(['a', 'b']);
      for (var i = 1; i <= 3; i++) {
        await ns[0]
            .mesh
            .broadcastLocation(latitude: i.toDouble(), longitude: 30);
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(ns[0].mesh.pendingCount, 1);
      await ns[0].mesh.stop();
      await ns[0].start();
      expect(ns[0].mesh.pendingCount, 1);

      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio);
      await settle();
      expect(ns[1].received.single.latitude, 3);
    });
  });

  group('first acceptance', () {
    test(
        'with a peer in range a message is accepted by the time the send completes',
        () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      final reported = <String>[];
      final askedInside = <bool>[];
      ns[0].mesh.onMessageAccepted.listen((m) {
        reported.add(m.id);
        askedInside.add(ns[0].mesh.isAccepted(m.id));
      });
      final sent = await ns[0].mesh.sendText('selam');
      expect(ns[0].mesh.isAccepted(sent.id), isTrue);
      await settle();
      expect(reported, [sent.id]);
      expect(askedInside, [true], reason: 'the event and the question agree');
      expect(ns[0].mesh.isAccepted('no-such-id'), isFalse);
    });

    test('a sender sees its own message before the news that it was accepted',
        () async {
      // The chat recipe adds the bubble on onMessage and ticks it on
      // onMessageAccepted: the tick must never come first.
      final ns = await network(['a', 'b']);
      chain(ns);
      final order = <String>[];
      ns[0].mesh.onMessage.listen((m) => order.add('message ${m.id}'));
      ns[0].mesh.onMessageAccepted.listen((m) => order.add('accepted ${m.id}'));
      final sent = await ns[0].mesh.sendText('selam');
      await settle();
      expect(order, ['message ${sent.id}', 'accepted ${sent.id}']);
    });

    test(
        'with nobody in range it waits, and is reported when a peer turns up — once',
        () async {
      final ns = await network(['a', 'b', 'c']);
      final reported = <String>[];
      ns[0].mesh.onMessageAccepted.listen((m) => reported.add(m.id));
      final sent = await ns[0].mesh.sendText('kimse var mı');
      await settle();
      expect(ns[0].mesh.isAccepted(sent.id), isFalse);
      expect(reported, isEmpty);

      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio);
      await settle();
      expect(ns[0].mesh.isAccepted(sent.id), isTrue);
      expect(reported, [sent.id]);

      await Future<void>.delayed(
          const Duration(milliseconds: 2100)); // sighting flush gap
      air.link(ns[0].radio, ns[2].radio);
      ns[0].radio.sight(ns[2].radio);
      await settle();
      expect(ns[2].received, hasLength(1));
      expect(reported, hasLength(1),
          reason: 'a second peer is not a second report');
    });

    test('a relay does not report the messages it passes on', () async {
      final ns = await network(['a', 'b', 'c']);
      chain(ns);
      final reported = <String>[];
      ns[1].mesh.onMessageAccepted.listen((m) => reported.add(m.id));
      final sent = await ns[0].mesh.sendText('x');
      await settle();
      expect(ns[2].received, hasLength(1));
      expect(reported, isEmpty);
      expect(ns[1].mesh.isAccepted(sent.id), isTrue,
          reason: 'b does know that c took it');
    });

    test(
        'after a restart the message counts as waiting again until a peer takes it',
        () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      final sent = await ns[0].mesh.sendText('x');
      expect(ns[0].mesh.isAccepted(sent.id), isTrue);
      await ns[0].mesh.stop();
      await ns[0].start();
      expect(ns[0].mesh.isAccepted(sent.id), isFalse,
          reason: 'who has it is not remembered');
    });
  });

  group('custom transports', () {
    test('a transport that fails to start does not take the others down',
        () async {
      final healthy = FakeRadio(air, const MeshConfig());
      final mesh = MeshNetwork.custom(
          config: const MeshConfig(),
          transports: [_BrokenRadio(air, const MeshConfig()), healthy]);
      addTearDown(mesh.dispose);
      await mesh.start(userId: 'x', userName: 'X');
      expect(mesh.isRunning, isTrue);
      expect(mesh.activeTransports, [TransportType.ble]);
      await mesh.sendText('hello');
      expect(healthy.broadcasts, 1);
    });

    test(
        'without the Bluetooth transport, withBleScanPaused simply runs the action',
        () async {
      final mesh = MeshNetwork.custom(
          config: const MeshConfig(),
          transports: [FakeRadio(air, const MeshConfig())]);
      addTearDown(mesh.dispose);
      expect(await mesh.withBleScanPaused(() async => 5), 5);
    });

    test('transports that share a type all carry the message', () async {
      final first = FakeRadio(air, const MeshConfig());
      final second = FakeRadio(air, const MeshConfig());
      final mesh = MeshNetwork.custom(
          config: const MeshConfig(), transports: [first, second]);
      addTearDown(mesh.dispose);
      await mesh.start(userId: 'x', userName: 'X');
      await mesh.sendText('hello');
      expect(first.broadcasts, 1);
      expect(second.broadcasts, 1,
          reason: 'the second transport of the same type was skipped');
    });

    test('a transport that is down is not written to; the other still is',
        () async {
      final down = FakeRadio(air, const MeshConfig());
      final up = FakeRadio(air, const MeshConfig());
      final mesh = MeshNetwork.custom(
          config: const MeshConfig(), transports: [down, up]);
      addTearDown(mesh.dispose);
      await mesh.start(userId: 'x', userName: 'X');
      down.active = false;
      await mesh.sendText('hello');
      expect(down.broadcasts, 0);
      expect(up.broadcasts, 1);
    });
  });

  group('lifecycle and limits', () {
    test('sending before start or after stop fails loudly', () async {
      final n = Node(air, 'a');
      nodes.add(n);
      expect(() => n.mesh.sendText('x'), throwsStateError);
      await n.start();
      await n.mesh.stop();
      expect(() => n.mesh.sendText('x'), throwsStateError);
      await n.start();
      expect(n.mesh.isRunning, isTrue,
          reason: 'a stopped mesh can start again');
    });

    test('an SOS refused because the mesh is not running changes nothing',
        () async {
      final n = Node(air, 'a');
      nodes.add(n);
      expect(n.mesh.sendSos, throwsStateError);
      expect(n.mesh.strategy, TransportStrategy.balanced);
    });

    test('cancelSos gives back what sendSos replaced, not what the app chose',
        () async {
      final ns = await network(['a']);
      final mesh = ns[0].mesh;
      mesh.setStrategy(TransportStrategy.emergency); // the app's own choice
      await mesh.sendSos();
      await mesh.cancelSos();
      expect(mesh.strategy, TransportStrategy.emergency);

      mesh.setStrategy(TransportStrategy.lowPower);
      await mesh.sendSos();
      expect(mesh.strategy, TransportStrategy.emergency);
      await mesh.sendSos(latitude: 1, longitude: 2); // again, with a position
      await mesh.cancelSos();
      expect(mesh.strategy, TransportStrategy.lowPower);

      await mesh.sendSos();
      mesh.setStrategy(TransportStrategy.maxPerformance); // chosen meanwhile
      await mesh.cancelSos();
      expect(mesh.strategy, TransportStrategy.maxPerformance);
    });

    test('payloads over the limit are refused; empty user ids too', () async {
      final ns =
          await network(['a'], config: const MeshConfig(maxPayloadBytes: 8));
      expect(() => ns[0].mesh.sendText('çok uzun mesaj'), throwsArgumentError);
      expect(() => ns[0].mesh.start(userId: '', userName: 'x'),
          throwsArgumentError);
      expect(() => ns[0].mesh.sendSos(latitude: 91, longitude: 0),
          throwsArgumentError);
      expect(() => ns[0].mesh.sendSos(latitude: 39.9), throwsArgumentError,
          reason: 'half a position is a mistake, not a position');
      expect(() => ns[0].mesh.cancelSos(longitude: 32.8), throwsArgumentError);
    });

    test('a payload that fits as text but not once encoded is refused at once',
        () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      // A control character is six bytes on the wire.
      expect(() => ns[0].mesh.sendText('\u0001' * 11000), throwsArgumentError);
      await settle();
      expect(ns[0].mesh.pendingCount, 0);
      expect(await ns[0].mesh.getMessages(), isEmpty,
          reason: 'not stored, not reported: it never existed');

      await ns[0].mesh.sendText('"' * 16000); // doubles, and still fits
      await settle();
      expect(ns[1].received.single.payload, hasLength(16000));
    });

    test('ids and names other devices would drop are refused at the source',
        () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      final tooLong = 'x' * (MeshMessage.maxIdLength + 1);
      final fresh = Node(air, 'c');
      nodes.add(fresh);
      expect(() => fresh.mesh.start(userId: tooLong, userName: 'x'),
          throwsArgumentError);
      expect(
          () => fresh.mesh.start(
              userId: 'c', userName: 'n' * (MeshMessage.maxNameLength + 1)),
          throwsArgumentError);
      expect(fresh.mesh.isRunning, isFalse);
      expect(() => ns[0].mesh.sendText('x', targetId: ''), throwsArgumentError,
          reason: 'null means everyone; an empty id is a mistake');
      expect(() => ns[0].mesh.sendCommand('x', targetId: tooLong),
          throwsArgumentError);
      await settle();
      expect(ns[1].received, isEmpty);
      expect(ns[0].mesh.pendingCount, 0, reason: 'nothing was queued');
    });

    test('the longest id and name still get through, both ways', () async {
      final id = 'i' * MeshMessage.maxIdLength;
      final ns = await network(['b']);
      final long = Node(air, id);
      nodes.add(long);
      air.link(long.radio, ns[0].radio);
      await long.mesh
          .start(userId: id, userName: 'n' * MeshMessage.maxNameLength);
      await long.mesh.sendText('hi', targetId: 'b');
      await settle();
      expect(ns[0].received.single.senderId, id);
      expect(
          ns[0].received.single.senderName.length, MeshMessage.maxNameLength);
      await ns[0].mesh.sendText('yo', targetId: id);
      await settle();
      expect(long.received.single.payload, 'yo');
    });

    test('overlapping start and stop calls leave a consistent state', () async {
      final n = Node(air, 'a');
      nodes.add(n);
      await Future.wait([n.start(), n.mesh.stop(), n.start()]);
      expect(n.mesh.isRunning, isTrue);
      expect(n.radio.active, isTrue);
    });

    test(
        'active transports are reported when the radio goes and when it is back',
        () async {
      final ns = await network(['a']);
      final changes = <List<TransportType>>[];
      final sub = ns[0].mesh.onActiveTransportsChanged.listen(changes.add);
      ns[0].radio.active = false; // Bluetooth off
      await settle();
      ns[0].radio.active = true; // back, and re-established
      await settle();
      ns[0].radio.active = true; // no change, no event
      await settle();
      expect(changes, [
        <TransportType>[],
        [TransportType.ble]
      ]);
      // Cancels at once, as a plain Future<void> (onTimeout's type must fit).
      await sub.cancel().timeout(const Duration(seconds: 1), onTimeout: () {});
    });

    test('dispose during traffic is safe and final', () async {
      final ns = await network(['a', 'b']);
      chain(ns);
      final sending = ns[0].mesh.sendText('son');
      await ns[1].mesh.dispose();
      await sending;
      await settle();
      expect(() => ns[1].start(), throwsStateError);
    });

    test('history is kept in memory when persistence is off', () async {
      final ns = await network(['a', 'b'],
          config: const MeshConfig(persistData: false));
      chain(ns);
      await ns[0].mesh.sendText('bir');
      await settle();
      final history = await ns[1].mesh.getMessages();
      expect(history.single.payload, 'bir');
    });

    test('history is what this user sent and received, not what it carried',
        () async {
      final ns = await network(['a', 'b', 'c']);
      chain(ns);
      await ns[0].mesh.sendText('herkese');
      await ns[0].mesh.sendText('yalnız c', targetId: 'c');
      await ns[1].mesh.sendText('b den a ya', targetId: 'a');
      await settle();
      Future<Set<String>> history(Node n) async =>
          {for (final m in await n.mesh.getMessages()) m.payload};
      expect(await history(ns[0]), {'herkese', 'yalnız c', 'b den a ya'});
      expect(await history(ns[1]), {'herkese', 'b den a ya'},
          reason: 'b relayed "yalnız c" and never reported it');
      expect(await history(ns[2]), {'herkese', 'yalnız c'});
    });

    test('history fills its limit past the messages carried for others',
        () async {
      final ns = await network(['a', 'b', 'c']);
      chain(ns);
      for (var i = 0; i < 3; i++) {
        await ns[0].mesh.sendText('herkese $i');
      }
      for (var i = 0; i < 5; i++) {
        await ns[0].mesh.sendText('yalnız c $i', targetId: 'c'); // the newest
      }
      await settle();
      final history = await ns[1].mesh.getMessages(limit: 3);
      expect({for (final m in history) m.payload},
          {'herkese 0', 'herkese 1', 'herkese 2'});
      expect(await ns[1].mesh.getMessages(limit: 2), hasLength(2));
      expect(await ns[1].mesh.getMessages(limit: 0), isEmpty);
    });

    test('what could not be accepted again is dropped from the store at start',
        () async {
      final store = MemoryMeshStore();
      final now = DateTime.now();
      final old = now.subtract(const Duration(hours: 30));
      await store.insertMessage(MeshMessage(
          id: 'old',
          senderId: 'x',
          senderName: 'X',
          type: MessageType.text,
          priority: MessagePriority.normal,
          payload: 'eski',
          createdAt: old,
          expiresAt: old.add(const Duration(hours: 6))));
      await store.upsertNode(MeshNode(
          id: 'gone',
          name: 'Gone',
          lastSeen: now.subtract(const Duration(days: 8))));
      await store.upsertNode(MeshNode(id: 'near', name: 'Near', lastSeen: now));
      final mesh = MeshNetwork.custom(
          config: const MeshConfig(),
          transports: [FakeRadio(air, const MeshConfig())],
          store: store);
      expect(await mesh.getMessages(), hasLength(1),
          reason: 'before the first start: whatever the store holds');
      await mesh.start(userId: 'a', userName: 'A');
      expect(await store.getMessages(), isEmpty,
          reason: 'a phone that never runs for long must not keep it for ever');
      expect(mesh.knownNodes.keys, ['near']);
      expect([for (final n in await mesh.getNodes()) n.id], ['near']);
      await mesh.dispose();
    });

    test('settings no phone could work with are refused at creation', () {
      for (final config in const [
        MeshConfig(messageTtl: Duration.zero),
        MeshConfig(sosTtl: Duration(seconds: -1)),
        MeshConfig(commandTtl: Duration.zero),
        MeshConfig(bleScanDuration: Duration.zero),
        MeshConfig(bleRescanInterval: Duration.zero),
        MeshConfig(staleNodeThreshold: Duration.zero),
        MeshConfig(maxClockSkew: Duration(seconds: -1)),
      ]) {
        expect(() => MeshNetwork.custom(config: config, transports: const []),
            throwsArgumentError);
      }
    });
  });

  group('TransportSelector', () {
    const selector = TransportSelector();
    final both = {TransportType.ble, TransportType.nearby};
    MeshMessage msg(MessagePriority p) => MeshMessage(
          id: 'x',
          senderId: 'a',
          senderName: '',
          type: MessageType.text,
          priority: p,
          payload: '',
          createdAt: DateTime(2026),
          expiresAt: DateTime(2027),
        );

    test('saving power means BLE only, unless it is critical', () {
      expect(
          selector.select(
              message: msg(MessagePriority.normal),
              strategy: TransportStrategy.lowPower,
              batteryLevel: null,
              running: both),
          [TransportType.ble]);
      expect(
          selector.select(
              message: msg(MessagePriority.normal),
              strategy: TransportStrategy.balanced,
              batteryLevel: 0.1,
              running: both),
          [TransportType.ble]);
      expect(
          selector.select(
              message: msg(MessagePriority.critical),
              strategy: TransportStrategy.lowPower,
              batteryLevel: 0.05,
              running: both),
          [TransportType.ble, TransportType.nearby]);
    });

    test('retries slow down to save power and speed up in an emergency', () {
      Duration every(TransportStrategy s, [double? battery]) =>
          selector.retryInterval(s, battery);
      expect(every(TransportStrategy.emergency), const Duration(seconds: 10));
      expect(
          every(TransportStrategy.maxPerformance), const Duration(seconds: 15));
      expect(every(TransportStrategy.balanced), const Duration(seconds: 30));
      expect(every(TransportStrategy.lowPower), const Duration(seconds: 60));
      expect(
          every(TransportStrategy.emergency, 0.1), const Duration(seconds: 120),
          reason: 'an almost empty battery comes first');
    });

    test('a message is never left without a road', () {
      expect(
          selector.select(
              message: msg(MessagePriority.low),
              strategy: TransportStrategy.lowPower,
              batteryLevel: 0.05,
              running: {TransportType.nearby}),
          [TransportType.nearby]);
      expect(
          selector.select(
              message: msg(MessagePriority.low),
              strategy: TransportStrategy.balanced,
              batteryLevel: null,
              running: const {}),
          isEmpty);
    });
  });

  group('MeshConfig', () {
    test('the longest lifetime counts every kind of message', () {
      expect(const MeshConfig().maxTtl, const Duration(hours: 24));
      const long = MeshConfig(commandTtl: Duration(hours: 72));
      expect(long.maxTtl, const Duration(hours: 72));
      expect(long.maxAge, const Duration(hours: 73));
    });

    test('a command that outlives the other messages is still taken late',
        () async {
      var now = DateTime(2026, 1, 1, 12);
      const config = MeshConfig(commandTtl: Duration(hours: 72));
      final ns = [
        for (final id in ['a', 'b'])
          Node(air, id, config: config, clock: () => now)
      ];
      nodes.addAll(ns);
      for (final n in ns) {
        await n.start();
      }
      await ns[0].mesh.sendCommand('standing order');
      now = now.add(const Duration(hours: 26));
      air.link(ns[0].radio, ns[1].radio);
      ns[0].radio.sight(ns[1].radio);
      await settle();
      expect(ns[1].received.single.payload, 'standing order');
    });

    List<Object?> fields(MeshConfig c) => [
          c.serviceName,
          c.transports,
          c.bleServiceUuid,
          c.bleTxCharUuid,
          c.bleScanDuration,
          c.bleRescanInterval,
          c.commercialBleLicense,
          c.networkKey,
          c.maxClockSkew,
          c.maxHops,
          c.messageTtl,
          c.sosTtl,
          c.commandTtl,
          c.maxPayloadBytes,
          c.strategy,
          c.persistData,
          c.databaseName,
          c.staleNodeThreshold,
          c.enableLogging,
        ];

    test('copyWith changes what it is given and keeps the rest', () {
      const base = MeshConfig();
      final teamKey = key();
      final changed = base.copyWith(
        serviceName: 'team',
        transports: {TransportType.ble, TransportType.nearby},
        bleServiceUuid: '11111111-2222-3333-4444-555555555555',
        bleTxCharUuid: '11111111-2222-3333-4444-666666666666',
        bleScanDuration: const Duration(seconds: 3),
        bleRescanInterval: const Duration(seconds: 7),
        commercialBleLicense: true,
        networkKey: teamKey,
        maxClockSkew: const Duration(minutes: 9),
        maxHops: 4,
        messageTtl: const Duration(hours: 2),
        sosTtl: const Duration(hours: 3),
        commandTtl: const Duration(minutes: 4),
        maxPayloadBytes: 512,
        strategy: TransportStrategy.lowPower,
        persistData: false,
        databaseName: 'team.db',
        staleNodeThreshold: const Duration(days: 2),
        enableLogging: !base.enableLogging,
      );
      expect(fields(changed), [
        'team',
        {TransportType.ble, TransportType.nearby},
        '11111111-2222-3333-4444-555555555555',
        '11111111-2222-3333-4444-666666666666',
        const Duration(seconds: 3),
        const Duration(seconds: 7),
        true,
        teamKey,
        const Duration(minutes: 9),
        4,
        const Duration(hours: 2),
        const Duration(hours: 3),
        const Duration(minutes: 4),
        512,
        TransportStrategy.lowPower,
        false,
        'team.db',
        const Duration(days: 2),
        !base.enableLogging,
      ]);
      expect(fields(changed.copyWith()), fields(changed));
      expect(fields(base.copyWith()), fields(base));
    });
  });

  group('MemoryMeshStore', () {
    test('beyond its limit it drops what matters least, not what came first',
        () async {
      final now = DateTime(2026, 1, 1, 12);
      MeshMessage stored(String id, MessageType type, MessagePriority priority,
              Duration ttl) =>
          MeshMessage(
            id: id,
            senderId: 's',
            senderName: 'S',
            type: type,
            priority: priority,
            payload: '',
            createdAt: now,
            expiresAt: now.add(ttl),
            visitedNodes: const ['s'],
          );
      final store = MemoryMeshStore(maxMessages: 3);
      await store.insertMessage(stored('sos', MessageType.sos,
          MessagePriority.critical, const Duration(hours: 24)));
      await store.insertMessage(stored('text', MessageType.text,
          MessagePriority.normal, const Duration(hours: 6)));
      // The longest-lived beacon comes first: of equals, age does not decide.
      for (var i = 0; i < 5; i++) {
        await store.insertMessage(stored('beacon$i', MessageType.beacon,
            MessagePriority.low, Duration(minutes: 20 - i)));
      }
      expect([for (final m in await store.getLiveMessages(now)) m.id],
          ['sos', 'text', 'beacon0']);
      expect(
          await store.insertMessage(stored('sos', MessageType.sos,
              MessagePriority.critical, const Duration(hours: 24))),
          isFalse,
          reason: 'still known: a copy is a copy');
    });
  });

  group('MeshNode', () {
    MeshNode at(double? latitude, double? longitude) => MeshNode(
        id: 'n',
        name: 'N',
        lastSeen: DateTime.now(),
        latitude: latitude,
        longitude: longitude);

    test('distanceTo is the distance over the ground, in metres', () {
      // One degree of a great circle on a sphere of 6371 km.
      expect(at(0, 0).distanceTo(at(1, 0)), closeTo(111195, 1));
      expect(at(0, 0).distanceTo(at(0, 1)), closeTo(111195, 1));
      expect(at(41, 29).distanceTo(at(41, 29)), 0);
      expect(at(41, 29).distanceTo(at(null, null)), isNull,
          reason: 'no position, no distance');
    });

    test('a node is online while it was heard from recently', () {
      final now = DateTime.now();
      MeshNode seen(Duration ago) =>
          MeshNode(id: 'n', name: 'N', lastSeen: now.subtract(ago));
      expect(seen(const Duration(minutes: 1)).isOnline(), isTrue);
      expect(seen(const Duration(minutes: 6)).isOnline(), isFalse);
      expect(
          seen(const Duration(minutes: 6))
              .isOnline(threshold: const Duration(minutes: 10)),
          isTrue);
    });
  });
}

/// A store that forgets every message at once.
class _ForgetfulStore extends MemoryMeshStore {
  @override
  Future<bool> insertMessage(MeshMessage message) async => true;
}

/// A radio whose driver fails while it comes up.
class _BrokenRadio extends FakeRadio {
  _BrokenRadio(super.air, super.config);

  @override
  Future<bool> start({required String userId}) async =>
      throw StateError('radio down');
}
