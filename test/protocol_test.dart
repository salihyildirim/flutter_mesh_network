import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_mesh_network/src/protocol/peer_token.dart';
import 'package:flutter_mesh_network/src/routing/seen_ids.dart';
import 'package:flutter_test/flutter_test.dart';

final t0 = DateTime(2026, 11, 4, 3);

MeshMessage message({
  String payload = 'Bina girişindeyim — şğüöçı 🚑',
  MessageType type = MessageType.text,
  int hop = 0,
  int maxHops = 10,
  Duration ttl = const Duration(minutes: 10),
  List<String> via = const ['a'],
}) =>
    MeshMessage(
      id: 'm1',
      senderId: 'a',
      senderName: 'Ahmet',
      type: type,
      priority: MessagePriority.normal,
      payload: payload,
      latitude: 39.9,
      longitude: 32.8,
      hopCount: hop,
      maxHops: maxHops,
      createdAt: t0,
      expiresAt: t0.add(ttl),
      visitedNodes: via,
    );

List<int> key([int seed = 1]) => List.generate(32, (i) => (i * 7 + seed) % 256);

Uint8List body(Uint8List frame) =>
    Uint8List.sublistView(frame, Frame.headerLength);

void main() {
  group('Frame', () {
    test('survives any chunking, including one byte at a time', () {
      final payload =
          utf8.encode('{"x":"}"}' * 50); // "}" everywhere: no heuristics
      final frame = Frame.wrap(payload);
      for (final size in [1, 2, 7, 20, 244, frame.length]) {
        final reader = FrameReader();
        final out = <Uint8List>[];
        for (var i = 0; i < frame.length; i += size) {
          out.addAll(reader.add(frame.sublist(i, min(i + size, frame.length))));
        }
        expect(out.single, payload, reason: 'chunk size $size');
        expect(reader.pending, 0);
      }
    });

    test('two frames in one chunk, and a frame split across chunks', () {
      final a = Frame.wrap([1, 2, 3]), b = Frame.wrap([4, 5]);
      final reader = FrameReader();
      final joined = [...a, ...b.sublist(0, 4)];
      expect(reader.add(joined), [
        [1, 2, 3]
      ]);
      expect(reader.add(b.sublist(4)), [
        [4, 5]
      ]);
    });

    test('garbage and impossible lengths are discarded, then reading resumes',
        () {
      final reader = FrameReader();
      expect(reader.add([0x7B, 0x22, 0x61, 0x22, 0x3A, 0x31, 0x7D]),
          isEmpty); // old JSON
      expect(reader.pending, 0);
      final huge = Uint8List(6)
        ..[0] = Frame.magic
        ..[1] = Frame.version;
      ByteData.sublistView(huge).setUint32(2, Frame.maxBodyLength + 1);
      expect(reader.add(huge), isEmpty);
      expect(reader.pending, 0, reason: 'a sender cannot make us buffer 4 GB');
      expect(reader.add(Frame.wrap([9])), [
        [9]
      ]);
    });

    test('a frame abandoned half-way does not corrupt the next one', () {
      final reader = FrameReader(staleAfter: const Duration(seconds: 10));
      final first = Frame.wrap(List.filled(100, 1));
      reader.add(first.sublist(0, 40), now: t0);
      final second = Frame.wrap([7, 7]);
      expect(reader.add(second, now: t0.add(const Duration(seconds: 11))), [
        [7, 7]
      ]);
    });

    test('oversized bodies cannot be framed', () {
      expect(() => Frame.wrap(Uint8List(Frame.maxBodyLength + 1)),
          throwsArgumentError);
    });
  });

  group('MeshCodec', () {
    final plain = MeshCodec(const MeshConfig());
    final sealed = MeshCodec(MeshConfig(networkKey: key()));

    test('plain round trip keeps every field; lifetime travels as a duration',
        () {
      final m = message();
      final sentAt = t0.add(const Duration(minutes: 3)); // 7 min of life left
      final receivedAt = sentAt
          .add(const Duration(minutes: 20)); // receiver's clock 20 min ahead
      final back = plain.decode(body(plain.encode(m, now: sentAt)),
          receivedAt: receivedAt)!;
      expect([back.id, back.senderId, back.senderName, back.type, back.payload],
          [m.id, m.senderId, m.senderName, m.type, m.payload]);
      expect([
        back.latitude,
        back.longitude,
        back.hopCount,
        back.visitedNodes
      ], [
        39.9,
        32.8,
        0,
        ['a']
      ]);
      expect(back.createdAt, t0);
      expect(back.expiresAt, receivedAt.add(const Duration(minutes: 7)),
          reason: 'clock differences neither shorten nor stretch the lifetime');
    });

    test('sealed: round trip, nothing readable on the air', () {
      final frame = sealed.encode(message(), now: t0);
      final back = sealed.decode(body(frame), receivedAt: t0)!;
      expect(back.payload, message().payload);
      final air = latin1.decode(frame);
      for (final secret in ['Ahmet', 'girişindeyim', '39.9', '"a"']) {
        expect(air.contains(secret), isFalse, reason: secret);
      }
    });

    test(
        'sealed: wrong key, tampering, downgrade and cross-reading are rejected',
        () {
      final frame = body(sealed.encode(message(), now: t0));
      expect(
          MeshCodec(MeshConfig(networkKey: key(2)))
              .decode(frame, receivedAt: t0),
          isNull);
      for (final i in [1, 15, frame.length ~/ 2, frame.length - 1]) {
        final bad = Uint8List.fromList(frame)..[i] ^= 0x01;
        expect(sealed.decode(bad, receivedAt: t0), isNull,
            reason: 'byte $i flipped');
      }
      expect(
          sealed.decode(body(plain.encode(message(), now: t0)), receivedAt: t0),
          isNull,
          reason: 'a keyed network never accepts plaintext');
      expect(plain.decode(frame, receivedAt: t0), isNull);
    });

    test('a key of the wrong length fails loudly', () {
      expect(() => MeshCodec(MeshConfig(networkKey: key().sublist(0, 16))),
          throwsArgumentError);
      expect(() => MeshCodec(MeshConfig(networkKey: const [])),
          throwsArgumentError);
    });

    test('untrusted input never throws', () {
      final rng = Random(42);
      for (var i = 0; i < 500; i++) {
        final junk = List.generate(rng.nextInt(200), (_) => rng.nextInt(256));
        expect(plain.decode(junk), isNull);
        expect(sealed.decode(junk), isNull);
      }
      expect(plain.decode(const []), isNull);
      expect(plain.decode([0, ...utf8.encode('[1,2]')]), isNull);
    });

    test('validation: unknown types, bad fields, size and hop limits', () {
      Map<String, dynamic> wire() => message().toWire(t0);
      MeshMessage? decode(Map<String, dynamic> w, {MeshCodec? codec}) =>
          (codec ?? plain)
              .decode([0, ...utf8.encode(jsonEncode(w))], receivedAt: t0);

      expect(decode(wire()), isNotNull);
      expect(decode(wire()..['type'] = 'teleport'), isNull,
          reason: 'a newer type must not be mistaken for text');
      expect(decode(wire()..['pri'] = 'urgentest'), isNull);
      expect(decode(wire()..['hop'] = -1), isNull);
      expect(decode(wire()..['ttl'] = 0), isNull);
      expect(decode(wire()..['id'] = ''), isNull);
      expect(decode(wire()..['id'] = 'x' * 500), isNull);
      expect(decode(wire()..['lat'] = 91), isNull);
      expect(decode(wire()..['body'] = 42), isNull);
      expect(decode(wire()..['via'] = List.filled(40, 'n')), isNull);
      expect(decode(wire()..['max'] = 1000), isNull,
          reason: 'absurd hop limit');
      expect(
          decode(wire()
            ..['hop'] = 11
            ..['max'] = 10),
          isNull,
          reason: 'travelled further than its own limit');
      final small = MeshCodec(const MeshConfig(maxPayloadBytes: 10));
      expect(decode(wire(), codec: small), isNull,
          reason: 'payload over the limit');

      final far = decode(wire()
        ..['hop'] = 30
        ..['max'] = 60
        ..['ttl'] = const Duration(days: 365).inMilliseconds)!;
      expect(far.hopCount, 30, reason: 'delivered however far it came');
      expect(far.maxHops, 60,
          reason: 'the sender\'s limit is kept; relays apply their own');
      expect(far.expiresAt, t0.add(const Duration(hours: 24)),
          reason: 'a peer cannot ask for a longer life than the longest TTL');
    });

    test(
        'time binding: captured frames cannot be replayed once their age is out',
        () {
      final frame =
          body(plain.encode(message(ttl: const Duration(hours: 24)), now: t0));
      expect(
          plain.decode(frame,
              receivedAt: t0.add(const Duration(hours: 24, minutes: 59))),
          isNotNull,
          reason: 'within maxTtl + clock skew');
      expect(
          plain.decode(frame,
              receivedAt: t0.add(const Duration(hours: 25, minutes: 1))),
          isNull,
          reason: 'older than maxTtl + clock skew');
      expect(
          plain.decode(frame,
              receivedAt: t0.subtract(const Duration(hours: 2))),
          isNull,
          reason: 'created too far in the future');
      final late =
          plain.decode(frame, receivedAt: t0.add(const Duration(hours: 23)))!;
      expect(late.expiresAt, t0.add(const Duration(hours: 25)),
          reason: 'the claimed 24 h of life is capped by the message\'s age');
      final skewed =
          MeshCodec(const MeshConfig(maxClockSkew: Duration(minutes: 5)));
      expect(
          skewed.decode(frame,
              receivedAt: t0.subtract(const Duration(minutes: 10))),
          isNull);
    });
  });

  group('PeerTokens', () {
    final open = PeerTokens(null);
    final team = PeerTokens(key());

    test('stable, short, distinct and not the id itself', () {
      expect(open.of('user-1'), open.of('user-1'));
      expect(open.of('user-1'), hasLength(8));
      expect(open.of('user-1'), isNot(open.of('user-2')));
      expect(open.of('user-1'), isNot(contains('user')));
    });

    test('a keyed network derives tokens nobody outside can compute', () {
      expect(team.of('user-1'), isNot(open.of('user-1')));
      expect(team.of('user-1'), PeerTokens(key()).of('user-1'),
          reason: 'same key, same token');
      expect(team.of('user-1'), isNot(PeerTokens(key(2)).of('user-1')));
      expect(team.netTag, isNot(open.netTag));
      expect(open.netTag, '0000');
      expect(team.netTag, PeerTokens(key()).netTag);
    });

    test(
        'parsed from Android service data, the iOS local name and a link identity',
        () {
      final token = team.of('user-1');
      expect(
          PeerTokens.parse(name: '', serviceData: team.serviceData('user-1')),
          (net: team.netTag, token: token));
      expect(
          PeerTokens.parse(
              name: team.advertisedName('user-1'), hasService: true),
          (net: team.netTag, token: token));
      expect(PeerTokens.fromIdentity(team.identity('user-1')),
          (net: team.netTag, token: token));
    });

    test(
        'fits the advertisement: iOS name 8 bytes, Android service data 7 bytes',
        () {
      // Apple: 28 bytes for the initial packet; a 128-bit UUID takes 18, a
      // name's header 2, so the name gets 8. Android scan response: 31 bytes,
      // 128-bit service data header 18, so 13 for the data.
      for (final id in ['a', 'user-1', 'ç' * 40]) {
        expect(utf8.encode(team.advertisedName(id)),
            hasLength(lessThanOrEqualTo(8)),
            reason: id);
        expect(team.serviceData(id), hasLength(7));
      }
    });

    test(
        'a name is not a token unless the advertisement lists the mesh service',
        () {
      final name = team.advertisedName('user-1');
      expect(PeerTokens.parse(name: name), isNull,
          reason: 'any device can be called 8 letters');
      expect(PeerTokens.parse(name: 'Speaker1', hasService: true)?.net,
          isNot(team.netTag));
    });

    test('anything else carries no token', () {
      expect(PeerTokens.parse(name: ''), isNull);
      expect(PeerTokens.parse(name: 'MSH_Ahmet', hasService: true), isNull,
          reason: '0.1.x advertisement');
      expect(
          PeerTokens.parse(name: 'MSH3${'z' * 16}', hasService: true), isNull,
          reason: 'old, cut by iOS');
      expect(PeerTokens.parse(name: 'abc!defg', hasService: true), isNull);
      expect(PeerTokens.parse(name: 'x', serviceData: [1, 2, 3]), isNull);
      expect(
          PeerTokens.parse(name: 'x', serviceData: [3, 0, 0, 1, 2, 3, 4, 5, 6]),
          isNull,
          reason: 'version 3 layout');
      expect(PeerTokens.fromIdentity([1, 2, 3]), isNull);
    });
  });

  group('SeenIds', () {
    test('remembers an id until its expiry, then lets it in again', () {
      final seen = SeenIds(100);
      final until = t0.add(const Duration(hours: 1));
      expect(seen.add('m', until, now: t0), isTrue);
      expect(seen.add('m', until, now: t0.add(const Duration(minutes: 59))),
          isFalse);
      expect(
          seen.contains('m', now: t0.add(const Duration(hours: 2))), isFalse);
      expect(
          seen.add('m', until, now: t0.add(const Duration(hours: 2))), isTrue);
    });

    test('stays bounded, dropping the ids forgotten soonest', () {
      final seen = SeenIds(10);
      for (var i = 0; i < 10; i++) {
        seen.add('m$i', t0.add(Duration(minutes: i + 1)), now: t0);
      }
      expect(
          seen.add('new', t0.add(const Duration(hours: 1)), now: t0), isTrue);
      expect(seen.length, lessThanOrEqualTo(10));
      expect(seen.contains('m9', now: t0), isTrue,
          reason: 'the longest-lived survive');
      expect(seen.contains('m0', now: t0), isFalse);
    });
  });

  group('MeshNode', () {
    test('storage round trip keeps what is stored; live state is not stored',
        () {
      final at = DateTime(2026, 12, 29, 10);
      final node = MeshNode(
        id: 'u1',
        name: 'Ada',
        status: NodeStatus.sos,
        latitude: 39.9,
        longitude: 32.8,
        connectionType: TransportType.nearby,
        lastSeen: at,
        signalStrength: -61,
        lastSighted: at,
        signalAt: at,
      );
      for (final map in [node.toJson(), node.toDbMap()]) {
        final back = MeshNode.fromJson(map);
        expect(back.id, 'u1');
        expect(back.name, 'Ada');
        expect(back.status, NodeStatus.sos);
        expect(back.latitude, 39.9);
        expect(back.longitude, 32.8);
        expect(back.connectionType, TransportType.nearby);
        expect(back.lastSeen, at);
        expect(back.signalStrength, -61);
        expect(back.lastSighted, isNull);
        expect(back.signalAt, isNull);
      }
      expect(
          node.toDbMap().keys.toSet(),
          {
            'id',
            'name',
            'status',
            'latitude',
            'longitude',
            'connectionType',
            'lastSeen',
            'signalStrength'
          },
          reason: 'exactly the columns of the nodes table');
    });

    test('a node heard only through relays has no connection type', () {
      final back = MeshNode.fromJson(
          MeshNode(id: 'u', name: 'N', lastSeen: DateTime(2026)).toDbMap());
      expect(back.connectionType, isNull);
      expect(back.status, NodeStatus.active);
    });
  });

  group('MeshMessage', () {
    test('storage JSON round trip', () {
      final m = message(via: const ['a', 'b']);
      final back = MeshMessage.fromJson(m.toJson());
      expect(back.toJson(), m.toJson());
      final db = MeshMessage.fromJson(m.toDbMap());
      expect(db.visitedNodes, ['a', 'b']);
      expect(db.type, m.type);
    });

    test('forwarding stamps the relay and counts the hop', () {
      final f = message().forwarded('b');
      expect(f.hopCount, 1);
      expect(f.visitedNodes, ['a', 'b']);
      expect(f.lastHop, 'b');
      expect(f.hasVisited('a'), isTrue);
      expect(f, message(), reason: 'equality is by id');
    });

    test('expiry is evaluated against the given time', () {
      final m = message(ttl: const Duration(minutes: 1));
      expect(m.isExpiredAt(t0), isFalse);
      expect(m.isExpiredAt(t0.add(const Duration(minutes: 1))), isTrue);
    });
  });
}
