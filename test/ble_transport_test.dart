// BleTransport on the real flutter_blue_plus Dart code, with the platform
// layer (what the native plugins report) and the package's own native
// channel faked. Covers what only shows between real phones: re-emitted scan
// lists, link identity, MTU timing, links as presence, Android writing back
// over a link an iPhone holds, iOS holding links, scan pauses, Location off.


import 'package:flutter/services.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_mesh_network/src/protocol/peer_token.dart';
import 'package:flutter_mesh_network/src/transport/ble_transport.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_air.dart' show settle;
import 'support/fake_fbp.dart';

const _channel = MethodChannel('flutter_mesh_network/ble');
final _key = List.generate(32, (i) => (i * 7 + 1) % 256);
final _config = MeshConfig(networkKey: _key);
final _service = Guid(_config.bleServiceUuid);
final _tx = Guid(_config.bleTxCharUuid);
final _tokens = PeerTokens(_key);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fbp = FakeFbp();
  setUpAll(() => FlutterBluePlusPlatform.instance = fbp);

  var serial = 0;
  late List<MethodCall> native;
  late DateTime now;
  final transports = <BleTransport>[];

  setUp(() {
    fbp.reset();
    native = [];
    now = DateTime(2026, 12, 2, 12);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      native.add(call);
      return call.method == 'start' ? true : null;
    });
  });

  tearDown(() async {
    for (final t in transports) {
      await t.dispose();
    }
    transports.clear();
  });

  /// A fresh address (flutter_blue_plus remembers devices across tests).
  String address() => 'AA:BB:CC:00:${((serial ~/ 256) % 256).toRadixString(16).padLeft(2, '0')}:'
      '${(serial++ % 256).toRadixString(16).padLeft(2, '0')}';

  Future<BleTransport> started({bool apple = false, MeshConfig? config}) async {
    final c = config ?? _config;
    final t = BleTransport(c, MeshCodec(c), _tokens, apple: apple, clock: () => now);
    transports.add(t);
    await t.start(userId: 'me', userName: 'Me');
    return t;
  }

  /// A phone of this network that runs the mesh service.
  FakeDevice phone({int mtu = 247}) =>
      fbp.add(FakeDevice(address(), mtu: mtu, service: (_service, _tx)));

  void advertiseAndroid(FakeDevice d, String user) =>
      fbp.advertise(d.id, services: [_service], serviceData: {_service: _tokens.serviceData(user)});

  void advertiseIphone(FakeDevice d, String user) =>
      fbp.advertise(d.id, services: [_service], name: _tokens.advertisedName(user));

  Future<void> fromNative(String method, Map<String, Object?> args) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.handlePlatformMessage(
          _channel.name, const StandardMethodCodec().encodeMethodCall(MethodCall(method, args)), (_) {});

  MeshMessage message(String text,
          {String from = 'me', MessagePriority priority = MessagePriority.normal}) =>
      MeshMessage(
        id: 'm${serial++}',
        senderId: from,
        senderName: 'Me',
        type: MessageType.text,
        priority: priority,
        payload: text,
        createdAt: now,
        expiresAt: now.add(const Duration(minutes: 10)),
        visitedNodes: [from],
      );

  List<int> identityOf(String user) => Frame.identity(_tokens.identity(user));

  test('an evacuation alarm (critical) is not held back by a back-off routine traffic earned',
      () async {
    final t = await started();
    final a = phone()..acceptWrites = false; // at the edge: writes fail
    advertiseAndroid(a, 'a');
    await settle();
    expect(await t.broadcast(message('buradayım', priority: MessagePriority.low)), isEmpty);
    a.acceptWrites = true; // closer now
    final before = a.connects;
    expect(await t.broadcast(message('rutin')), isEmpty, reason: 'routine traffic respects back-off');
    expect(a.connects, before);
    expect(await t.broadcast(message('TAHLİYE', priority: MessagePriority.critical)), {_tokens.of('a')});
  });

  test('a job walking many targets yields to an alarm queued meanwhile', () async {
    final t = await started();
    final peers = [for (var i = 0; i < 3; i++) phone()];
    for (final (i, p) in peers.indexed) {
      advertiseAndroid(p, 'p$i');
    }
    await settle();
    now = now.add(const Duration(seconds: 10));
    // The routine job takes the radio at once; the alarm is queued behind it.
    final low = t.broadcast(message('buradayım', priority: MessagePriority.low));
    final alarm = t.broadcast(message('TAHLİYE', priority: MessagePriority.critical));
    expect(await low, hasLength(1), reason: 'stops after one target: the alarm is waiting');
    expect(await alarm, hasLength(3));
  });

  test('iOS: while the app is awake the scan is renewed, so phones in range are seen again',
      () async {
    await started(apple: true, config: MeshConfig(networkKey: _key, bleRescanInterval: const Duration(milliseconds: 50)));
    final starts = fbp.scanStarts.length;
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(fbp.scanStarts.length, starts, reason: 'not before a minute has passed');
    now = now.add(const Duration(minutes: 1, seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(fbp.scanStarts.length, greaterThan(starts));
  });

  test('a phone that cannot advertise at all says so (retrying cannot help)', () async {
    final t = await started();
    await fromNative('onPeripheralState', {'advertising': false, 'serving': false, 'error': 5});
    await settle();
    expect(t.status.advertiseUnsupported, isTrue);
    expect(t.peripheralRetryPending, isFalse);
  });

  test('a phone that stopped advertising is not kept present by the re-emitted scan list', () async {
    final t = await started();
    final seen = <String?>[];
    t.sightings.listen((s) => seen.add(s.token));
    final a = phone(), b = phone();
    advertiseAndroid(a, 'a');
    await settle();
    for (var i = 0; i < 3; i++) {
      now = now.add(const Duration(seconds: 5));
      // Results are stamped by the wall clock on arrival: real advertisements
      // of one phone are ~100 ms apart, never within the same instant.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      advertiseAndroid(b, 'b'); // flutter_blue_plus re-emits a's old result each time
      await settle();
    }
    expect(seen.where((x) => x == _tokens.of('a')), hasLength(1));
    expect(seen.where((x) => x == _tokens.of('b')), hasLength(3));
  });

  test('a new link starts with the writer\'s identity; chunks follow the MTU reported after connecting',
      () async {
    final t = await started();
    final a = phone(mtu: 185);
    advertiseAndroid(a, 'a');
    await settle();
    final accepted = await t.broadcast(message('x' * 600));
    expect(accepted, {_tokens.of('a')});
    expect(a.writes.first, identityOf('me'));
    final chunks = a.writes.skip(1).toList();
    expect(chunks.map((c) => c.length).reduce((x, y) => x > y ? x : y), 182, reason: 'MTU 185 − 3');
    expect(chunks.length, greaterThan(1));
  });

  test('an open link stays a target after the advertisement went stale (a locked iPhone)', () async {
    final t = await started();
    final a = phone();
    advertiseIphone(a, 'a');
    await settle();
    expect(await t.broadcast(message('1')), {_tokens.of('a')});
    now = now.add(const Duration(minutes: 5)); // no advertisement since: iOS moved it out of reach
    expect(await t.broadcast(message('2')), {_tokens.of('a')});
    expect(a.connects, 1, reason: 'written over the link it already had');
  });

  test('Android: an iPhone linked to us is held, named by its identity and written back to', () async {
    final t = await started();
    final seen = <String?>[];
    t.sightings.listen((s) => seen.add(s.token));
    final iphone = phone(); // its GATT database is reachable over the link it opened
    await fromNative('onBleConnected', {'deviceId': iphone.id});
    await settle();
    expect(native.where((c) => c.method == 'holdInbound').map((c) => c.arguments['deviceId']),
        [iphone.id]);
    await fromNative('onBleData', {'deviceId': iphone.id, 'data': Uint8List.fromList(identityOf('i'))});
    await settle();
    expect(seen, contains(_tokens.of('i')), reason: 'a link is radio contact');

    expect(await t.broadcast(message('tahliye')), {_tokens.of('i')});
    expect(iphone.writes.first, identityOf('me'));
    expect(iphone.writes.length, greaterThan(1));
  });

  test('Android: our own outgoing link, reported by the GATT server too, is not an incoming one',
      () async {
    final t = await started();
    final a = phone();
    advertiseAndroid(a, 'a');
    await settle();
    await t.broadcast(message('x')); // opens the link
    await fromNative('onBleConnected', {'deviceId': a.id});
    await settle();
    expect(native.where((c) => c.method == 'holdInbound'), isEmpty);
  });

  test('iOS: links are held open to Android peers with nothing to send, two at most', () async {
    await started(apple: true);
    final peers = [phone(), phone(), phone()];
    for (final (i, p) in peers.indexed) {
      advertiseAndroid(p, 'p$i');
    }
    await settle();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await settle();
    final held = peers.where((p) => p.connects == 1).toList();
    expect(held, hasLength(2));
    for (final p in held) {
      expect(p.writes, [identityOf('me')], reason: 'only the identity: it says who holds the link');
    }
  });

  test('iOS: a hold slot that fails goes to another peer in range (reported only once)', () async {
    await started(apple: true);
    final gone1 = phone()..reachable = false, gone2 = phone()..reachable = false;
    advertiseAndroid(gone1, 'g1');
    advertiseAndroid(gone2, 'g2');
    final good = phone();
    advertiseAndroid(good, 'ok'); // both slots are busy trying the other two
    await settle();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await settle();
    expect(good.connects, 1, reason: 'a background iPhone would never hear of it again');
    expect(good.writes, [identityOf('me')]);
  });

  test('a new scan does not count the previous scan\'s results as fresh', () async {
    final t = await started();
    final seen = <String?>[];
    t.sightings.listen((s) => seen.add(s.token));
    final a = phone();
    advertiseAndroid(a, 'a');
    await settle();
    now = now.add(const Duration(seconds: 10));
    t.setTracking(true); // restarts the scan: flutter_blue_plus replays its last list
    await settle();
    t.setTracking(false);
    await settle();
    expect(seen.where((x) => x == _tokens.of('a')), hasLength(1));

    // The app reconfigures: a new transport, and a left before it started.
    advertiseAndroid(a, 'a'); // a's last advertisement, in the list the next listener replays
    await settle();
    await t.dispose();
    transports.remove(t);
    final again = await started();
    final seenAgain = <String?>[];
    again.sightings.listen((s) => seenAgain.add(s.token));
    await settle();
    expect(seenAgain, isNot(contains(_tokens.of('a'))), reason: 'replayed list is not a sighting');
    expect(await again.broadcast(message('x')), isEmpty);
  });

  test('iOS: a held link that drops restarts the scan, so the peer is found again', () async {
    await started(apple: true);
    final p = phone();
    advertiseAndroid(p, 'p');
    await settle();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(p.connects, 1);
    final starts = fbp.scanStarts.length;
    fbp.drop(p.id);
    await settle();
    expect(fbp.scanStarts.length, greaterThan(starts));
  });

  test('an identity starts over: the half frame of a dropped link is not glued onto the resend',
      () async {
    final t = await started();
    final got = <String>[];
    t.messages.listen((m) => got.add(m.payload));
    final frame = MeshCodec(_config).encode(message('bütün', from: 'x'), now: now);
    final half = frame.length ~/ 2;
    const id = 'CENTRAL-1';
    await fromNative('onBleData', {'deviceId': id, 'data': Uint8List.sublistView(frame, 0, half)});
    // The link died; the sender reconnects and starts over.
    await fromNative('onBleData', {'deviceId': id, 'data': Uint8List.fromList(identityOf('x'))});
    await fromNative('onBleData', {'deviceId': id, 'data': Uint8List.sublistView(frame, 0, half)});
    await fromNative('onBleData', {'deviceId': id, 'data': Uint8List.sublistView(frame, half)});
    await settle();
    expect(got, ['bütün']);
  });

  test('Android pauses discovery for a connect; iOS keeps scanning', () async {
    final android = await started();
    final a = phone();
    advertiseAndroid(a, 'a');
    await settle();
    now = now.add(const Duration(seconds: 10)); // past the scan-start spacing
    await android.broadcast(message('x'));
    await settle();
    expect(fbp.log.where((l) => l.startsWith('connect')), ['connect ${a.id}'],
        reason: 'no scan runs during the connect');
    expect(fbp.log.last, 'scan+', reason: 'discovery resumes after the radio work');
    await android.dispose();
    transports.remove(android);

    fbp.log.clear();
    final ios = await started(apple: true);
    final b = phone();
    advertiseAndroid(b, 'b'); // held at once on iOS
    await settle();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await ios.broadcast(message('y'));
    expect(fbp.log.where((l) => l.startsWith('connect')), ['connect ${b.id} (scanning)']);
    expect(fbp.log.skip(1), isNot(contains('scan-')),
        reason: 'a scan stopped on iOS may never restart: the app can be suspended first');
  });

  test('Location off (Android 11 and below): discovery is down and the status says why', () async {
    fbp.scanError = 'startScan: Location services are required for Bluetooth scan';
    final t = await started();
    expect(t.status.discovering, isFalse);
    expect(t.status.locationOff, isTrue);
  });

  test('discoverable only with advertising and the service in place; failures are retried', () async {
    final t = await started();
    final changes = <BleStatus>[];
    t.statusChanges.listen(changes.add);
    expect(t.status.discoverable, isFalse);
    expect(t.status.advertiseFailed, isFalse, reason: 'still starting is not a failure');
    await fromNative('onPeripheralState', {'advertising': true, 'serving': true});
    await settle();
    expect(t.status.discoverable, isTrue);
    expect(changes.last.discoverable, isTrue);

    await fromNative('onPeripheralState', {'advertising': false, 'serving': true, 'error': 2});
    await settle();
    expect(t.status.discoverable, isFalse);
    expect(t.peripheralRetryPending, isTrue, reason: 'too many advertisers: try again later');
    expect(t.status.advertiseFailed, isTrue);
  });

  test('advertising that the phone does not support is not retried', () async {
    final t = await started();
    await fromNative('onPeripheralState', {'advertising': false, 'serving': false, 'error': 5});
    await settle();
    expect(t.peripheralRetryPending, isFalse);
  });

  test('tracking reads the RSSI of linked peers (a locked iPhone is measured this way)', () async {
    final t = await started();
    final a = phone();
    a.rssi = -71;
    advertiseIphone(a, 'a');
    await settle();
    await t.broadcast(message('x'));
    final rssi = <int?>[];
    t.sightings.where((s) => s.token == _tokens.of('a')).listen((s) => rssi.add(s.rssi));
    t.setTracking(true);
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    t.setTracking(false);
    expect(a.rssiReads, greaterThan(0));
    expect(rssi, contains(-71));
  });

  test('a fifth link makes room first: at most four are open at once', () async {
    final t = await started();
    final peers = [for (var i = 0; i < 5; i++) phone()];
    for (final (i, p) in peers.indexed) {
      advertiseAndroid(p, 'p$i');
    }
    await settle();
    final accepted = await t.broadcast(message('herkese'));
    expect(accepted, hasLength(5));
    var open = 0, most = 0;
    for (final l in fbp.log) {
      if (l.startsWith('connect')) open++;
      if (l.startsWith('disconnect')) open--;
      if (open > most) most = open;
    }
    expect(most, 4);
  });

  test('a name is read as a token only next to the mesh service; other networks are ignored',
      () async {
    final t = await started();
    final seen = <PeerSighting>[];
    t.sightings.listen(seen.add);
    final stranger = phone();
    fbp.advertise(stranger.id, name: _tokens.advertisedName('s')); // no mesh service
    final other = phone();
    final otherTeam = PeerTokens(List.generate(32, (i) => i));
    fbp.advertise(other.id,
        services: [_service], serviceData: {_service: otherTeam.serviceData('o')});
    await settle();
    expect(seen, isEmpty);
    expect(await t.broadcast(message('x')), isEmpty);
  });
}
