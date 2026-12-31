// BleTransport on the real flutter_blue_plus Dart code, with the platform
// layer (what the native plugins report) and the package's own native
// channel faked. Covers what only shows between real phones: re-emitted scan
// lists, link identity, MTU timing, links as presence, Android writing back
// over a link an iPhone holds, iOS holding links, scan pauses, Location off.

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart' show FlutterBluePlus;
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

/// Housekeeping (idle links, link presence, held links, iOS scan renewal)
/// runs on the rescan tick: 30 s on a phone, every 50 ms here.
final _fast = MeshConfig(
    networkKey: _key, bleRescanInterval: const Duration(milliseconds: 50));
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
    // Real time as the base: the transport decodes with the real clock, so a fixed date would age out.
    now = DateTime.now();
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
  String address() =>
      'AA:BB:CC:00:${((serial ~/ 256) % 256).toRadixString(16).padLeft(2, '0')}:'
      '${(serial++ % 256).toRadixString(16).padLeft(2, '0')}';

  Future<BleTransport> started({bool apple = false, MeshConfig? config}) async {
    final c = config ?? _config;
    final t =
        BleTransport(c, MeshCodec(c), _tokens, apple: apple, clock: () => now);
    transports.add(t);
    await t.start(userId: 'me');
    return t;
  }

  /// A phone of this network that runs the mesh service.
  FakeDevice phone({int mtu = 247}) =>
      fbp.add(FakeDevice(address(), mtu: mtu, service: (_service, _tx)));

  void advertiseAndroid(FakeDevice d, String user) => fbp.advertise(d.id,
      services: [_service], serviceData: {_service: _tokens.serviceData(user)});

  void advertiseIphone(FakeDevice d, String user) => fbp.advertise(d.id,
      services: [_service], name: _tokens.advertisedName(user));

  Future<void> fromNative(String method, Map<String, Object?> args) =>
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .handlePlatformMessage(
              _channel.name,
              const StandardMethodCodec()
                  .encodeMethodCall(MethodCall(method, args)),
              (_) {});

  MeshMessage message(String text,
          {String from = 'me',
          MessagePriority priority = MessagePriority.normal}) =>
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

  /// Waits (real time) until [ok] holds. Ticks, RSSI reads and the settle
  /// delay run on real timers: a slow CI machine must not turn a margin into
  /// a failure.
  Future<void> eventually(bool Function() ok, {String? what}) async {
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) {
        fail('timed out${what == null ? '' : ': $what'}');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  test(
      'an evacuation alarm (critical) is not held back by a back-off routine traffic earned',
      () async {
    final t = await started();
    final a = phone()..acceptWrites = false; // at the edge: writes fail
    advertiseAndroid(a, 'a');
    await settle();
    expect(
        await t.broadcast(message('buradayım', priority: MessagePriority.low)),
        isEmpty);
    a.acceptWrites = true; // closer now
    final before = a.connects;
    expect(await t.broadcast(message('rutin')), isEmpty,
        reason: 'routine traffic respects back-off');
    expect(a.connects, before);
    expect(
        await t
            .broadcast(message('TAHLİYE', priority: MessagePriority.critical)),
        {_tokens.of('a')});
  });

  test('an alarm goes to the phones that answer before those in back-off',
      () async {
    final t = await started();
    final far = [for (var i = 0; i < 2; i++) phone()..acceptWrites = false];
    final near = [for (var i = 0; i < 5; i++) phone()];
    for (final (i, p) in far.indexed) {
      advertiseAndroid(p, 'far$i');
    }
    for (final (i, p) in near.indexed) {
      advertiseAndroid(p, 'near$i');
    }
    await settle();
    expect(await t.broadcast(message('rutin')), hasLength(5),
        reason: 'the two at the edge fail, and are in back-off from now on');
    fbp.log.clear();
    expect(
        await t
            .broadcast(message('TAHLİYE', priority: MessagePriority.critical)),
        hasLength(5));
    final order = [
      for (final l in fbp.log)
        if (l.startsWith('write ')) l.split(' ')[1]
    ];
    final lastNear = order.lastIndexWhere((id) => near.any((p) => p.id == id));
    final firstFar = order.indexWhere((id) => far.any((p) => p.id == id));
    expect(firstFar, greaterThan(lastNear),
        reason: 'a connect that probably fails costs seconds: $order');
  });

  test('a job walking many targets yields to an alarm queued meanwhile',
      () async {
    final t = await started();
    final peers = [for (var i = 0; i < 3; i++) phone()];
    for (final (i, p) in peers.indexed) {
      advertiseAndroid(p, 'p$i');
    }
    await settle();
    now = now.add(const Duration(seconds: 10));
    // The routine job takes the radio at once; the alarm is queued behind it.
    final low =
        t.broadcast(message('buradayım', priority: MessagePriority.low));
    final alarm =
        t.broadcast(message('TAHLİYE', priority: MessagePriority.critical));
    expect(await low, hasLength(1),
        reason: 'stops after one target: the alarm is waiting');
    expect(await alarm, hasLength(3));
  });

  test(
      'iOS: while the app is awake the scan is renewed, so phones in range are seen again',
      () async {
    await started(apple: true, config: _fast);
    final starts = fbp.scanStarts.length;
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(fbp.scanStarts.length, starts,
        reason: 'not before a minute has passed');
    // A tick a hair early still renews (else the renewal drifts by a whole tick).
    now =
        now.add(const Duration(seconds: 60) - const Duration(milliseconds: 10));
    await eventually(() => fbp.scanStarts.length > starts,
        what: 'scan renewed');
  });

  test('a phone that cannot advertise at all says so (retrying cannot help)',
      () async {
    final t = await started();
    await fromNative('onPeripheralState',
        {'advertising': false, 'serving': false, 'error': 5});
    await settle();
    expect(t.status.advertiseUnsupported, isTrue);
    expect(t.peripheralRetryPending, isFalse);
  });

  test(
      'a phone that stopped advertising is not kept present by the re-emitted scan list',
      () async {
    final t = await started();
    final seen = <String?>[];
    t.sightings.listen((s) => seen.add(s.token));
    // Continuous updates (tracking): every advertisement is a result, and
    // with each one flutter_blue_plus re-emits the scan's whole list.
    now = now.add(const Duration(seconds: 10)); // past the scan-start spacing
    t.setTracking(true);
    await settle();
    final a = phone(), b = phone();
    advertiseAndroid(a, 'a');
    await settle();
    for (var i = 0; i < 3; i++) {
      now = now.add(const Duration(seconds: 5));
      // Results are stamped by the wall clock on arrival: real advertisements
      // of one phone are ~100 ms apart, never within the same instant.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      advertiseAndroid(
          b, 'b'); // flutter_blue_plus re-emits a's old result each time
      await settle();
    }
    expect(seen.where((x) => x == _tokens.of('a')), hasLength(1));
    expect(seen.where((x) => x == _tokens.of('b')), hasLength(3));
  });

  test(
      'a new link starts with the writer\'s identity; chunks follow the MTU reported after connecting',
      () async {
    final t = await started();
    final a = phone(mtu: 185);
    advertiseAndroid(a, 'a');
    await settle();
    final accepted = await t.broadcast(message('x' * 600));
    expect(accepted, {_tokens.of('a')});
    expect(a.writes.first, identityOf('me'));
    final chunks = a.writes.skip(1).toList();
    expect(chunks.map((c) => c.length).reduce((x, y) => x > y ? x : y), 182,
        reason: 'MTU 185 − 3');
    expect(chunks.length, greaterThan(1));
  });

  test(
      'iOS: a held link keeps a phone a target after its advertisement went stale',
      () async {
    final t = await started(apple: true, config: _fast);
    final a = phone();
    advertiseAndroid(a, 'a'); // held at once
    await settle();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(a.connects, 1);
    now = now.add(const Duration(
        minutes: 5)); // not reported since (the app was in the background)
    await Future<void>.delayed(
        const Duration(milliseconds: 150)); // housekeeping runs
    expect(await t.broadcast(message('x')), {_tokens.of('a')});
    expect(a.connects, 1, reason: 'written over the link it holds');
  });

  test(
      'Android: an idle link is closed: it holds one of the phone\'s few connection slots',
      () async {
    final t = await started(config: _fast);
    final a = phone();
    advertiseAndroid(a, 'a');
    await settle();
    await t.broadcast(message('1'));
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(a.disconnects, 0, reason: 'used just now');
    now = now.add(const Duration(seconds: 100));
    await eventually(() => a.disconnects == 1, what: 'idle link closed');
  });

  test(
      'Android: an iPhone linked to us is held once it says who it is, and written back to',
      () async {
    final t = await started();
    final seen = <String?>[];
    t.sightings.listen((s) => seen.add(s.token));
    final iphone =
        phone(); // its GATT database is reachable over the link it opened
    await fromNative('onBleConnected', {'deviceId': iphone.id});
    await settle();
    expect(native.where((c) => c.method == 'holdInbound'), isEmpty,
        reason: 'every LE link of the phone is reported, a smartwatch\'s too');
    await fromNative('onBleData',
        {'deviceId': iphone.id, 'data': Uint8List.fromList(identityOf('i'))});
    await settle();
    expect(
        native
            .where((c) => c.method == 'holdInbound')
            .map((c) => c.arguments['deviceId']),
        [iphone.id]);
    expect(seen, contains(_tokens.of('i')), reason: 'a link is radio contact');

    expect(await t.broadcast(message('tahliye')), {_tokens.of('i')});
    expect(iphone.writes.first, identityOf('me'));
    expect(iphone.writes.length, greaterThan(1));
  });

  test(
      'Android: a link that never says who it is (another app\'s accessory) is left alone',
      () async {
    final t = await started();
    final watch = fbp.add(FakeDevice(address())); // no mesh service
    await fromNative('onBleConnected', {'deviceId': watch.id});
    await settle();
    expect(
        await t
            .broadcast(message('TAHLİYE', priority: MessagePriority.critical)),
        isEmpty);
    expect(watch.connects, 0);
    expect(native.where((c) => c.method == 'holdInbound'), isEmpty);
  });

  test(
      'Android: an iPhone holding a link to us counts as present on every tick, until it leaves',
      () async {
    final t = await started(config: _fast);
    final seen = <String?>[];
    t.sightings.listen((s) => seen.add(s.token));
    final iphone = phone();
    await fromNative('onBleConnected', {'deviceId': iphone.id});
    await fromNative('onBleData',
        {'deviceId': iphone.id, 'data': Uint8List.fromList(identityOf('i'))});
    // A locked iPhone is seen no other way.
    await eventually(() => seen.where((x) => x == _tokens.of('i')).length > 1,
        what: 'reported on ticks');
    await fromNative('onBleDisconnected', {'deviceId': iphone.id});
    await settle();
    final at = seen.length;
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(seen.skip(at), isNot(contains(_tokens.of('i'))));
    expect(await t.broadcast(message('x')), isEmpty);
  });

  test(
      'Android: our own outgoing link, reported by the GATT server too, is not an incoming one',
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

  test(
      'iOS: links are held open to Android peers with nothing to send, two at most',
      () async {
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
      expect(p.writes, [identityOf('me')],
          reason: 'only the identity: it says who holds the link');
    }
  });

  test(
      'iOS: a hold slot that fails goes to another peer in range (reported only once)',
      () async {
    await started(apple: true);
    final gone1 = phone()..reachable = false,
        gone2 = phone()..reachable = false;
    advertiseAndroid(gone1, 'g1');
    advertiseAndroid(gone2, 'g2');
    final good = phone();
    advertiseAndroid(good, 'ok'); // both slots are busy trying the other two
    // A background iPhone would never hear of it again.
    await eventually(() => good.connects == 1,
        what: 'the slot goes to the good peer');
    await settle();
    expect(good.writes, [identityOf('me')]);
  });

  test('a new scan does not count the previous scan\'s results as fresh',
      () async {
    final t = await started();
    final seen = <String?>[];
    t.sightings.listen((s) => seen.add(s.token));
    final a = phone();
    advertiseAndroid(a, 'a');
    await settle();
    now = now.add(const Duration(seconds: 10));
    t.setTracking(
        true); // restarts the scan: flutter_blue_plus replays its last list
    await settle();
    t.setTracking(false);
    await settle();
    expect(seen.where((x) => x == _tokens.of('a')), hasLength(1));

    // The app reconfigures: a new transport, and a left before it started.
    advertiseAndroid(a,
        'a'); // a's last advertisement, in the list the next listener replays
    await settle();
    await t.dispose();
    transports.remove(t);
    final again = await started();
    final seenAgain = <String?>[];
    again.sightings.listen((s) => seenAgain.add(s.token));
    await settle();
    expect(seenAgain, isNot(contains(_tokens.of('a'))),
        reason: 'replayed list is not a sighting');
    expect(await again.broadcast(message('x')), isEmpty);
  });

  test(
      'iOS: a held link that drops restarts the scan, so the peer is found again',
      () async {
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

  test(
      'an identity starts over: the half frame of a dropped link is not glued onto the resend',
      () async {
    final t = await started();
    final got = <String>[];
    t.messages.listen((m) => got.add(m.payload));
    final frame =
        MeshCodec(_config).encode(message('bütün', from: 'x'), now: now);
    final half = frame.length ~/ 2;
    const id = 'CENTRAL-1';
    await fromNative('onBleData',
        {'deviceId': id, 'data': Uint8List.sublistView(frame, 0, half)});
    // The link died; the sender reconnects and starts over.
    await fromNative('onBleData',
        {'deviceId': id, 'data': Uint8List.fromList(identityOf('x'))});
    await fromNative('onBleData',
        {'deviceId': id, 'data': Uint8List.sublistView(frame, 0, half)});
    await fromNative('onBleData',
        {'deviceId': id, 'data': Uint8List.sublistView(frame, half)});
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
    expect(fbp.log.last, 'scan+',
        reason: 'discovery resumes after the radio work');
    await android.dispose();
    transports.remove(android);

    fbp.log.clear();
    final ios = await started(apple: true);
    final b = phone();
    advertiseAndroid(b, 'b'); // held at once on iOS
    await settle();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await ios.broadcast(message('y'));
    expect(fbp.log.where((l) => l.startsWith('connect')),
        ['connect ${b.id} (scanning)']);
    expect(fbp.log.skip(1), isNot(contains('scan-')),
        reason:
            'a scan stopped on iOS may never restart: the app can be suspended first');
  });

  test(
      'Location off (Android 11 and below): discovery is down and the status says why',
      () async {
    fbp.scanError =
        'startScan: Location services are required for Bluetooth scan';
    final t = await started();
    expect(t.status.discovering, isFalse);
    expect(t.status.locationOff, isTrue);
  });

  test(
      'discoverable only with advertising and the service in place; failures are retried',
      () async {
    final t = await started();
    final changes = <BleStatus>[];
    t.statusChanges.listen(changes.add);
    expect(t.status.discoverable, isFalse);
    expect(t.status.advertiseFailed, isFalse,
        reason: 'still starting is not a failure');
    await fromNative(
        'onPeripheralState', {'advertising': true, 'serving': true});
    await settle();
    expect(t.status.discoverable, isTrue);
    expect(changes.last.discoverable, isTrue);

    await fromNative('onPeripheralState',
        {'advertising': false, 'serving': true, 'error': 2});
    await settle();
    expect(t.status.discoverable, isFalse);
    expect(t.peripheralRetryPending, isTrue,
        reason: 'too many advertisers: try again later');
    expect(t.status.advertiseFailed, isTrue);
  });

  test('advertising that the phone does not support is not retried', () async {
    final t = await started();
    await fromNative('onPeripheralState',
        {'advertising': false, 'serving': false, 'error': 5});
    await settle();
    expect(t.peripheralRetryPending, isFalse);
  });

  test(
      'tracking reads the RSSI of linked peers (a locked iPhone is measured this way)',
      () async {
    final t = await started();
    final a = phone();
    a.rssi = -71;
    advertiseIphone(a, 'a');
    await settle();
    await t.broadcast(message('x'));
    final rssi = <int?>[];
    t.sightings
        .where((s) => s.token == _tokens.of('a'))
        .listen((s) => rssi.add(s.rssi));
    t.setTracking(true);
    await eventually(() => rssi.contains(-71), what: 'link RSSI read');
    t.setTracking(false);
    expect(a.rssiReads, greaterThan(0));
  });

  test('a fifth link makes room first: at most four are open at once',
      () async {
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

  test(
      'a name is read as a token only next to the mesh service; other networks are ignored',
      () async {
    final t = await started();
    final seen = <PeerSighting>[];
    t.sightings.listen(seen.add);
    final stranger = phone();
    fbp.advertise(stranger.id,
        name: _tokens.advertisedName('s')); // no mesh service
    final other = phone();
    final otherTeam = PeerTokens(List.generate(32, (i) => i));
    fbp.advertise(other.id,
        services: [_service],
        serviceData: {_service: otherTeam.serviceData('o')});
    await settle();
    expect(seen, isEmpty);
    expect(await t.broadcast(message('x')), isEmpty);
  });

  /// Lets queued radio jobs (iOS holds) run.
  Future<void> holdsDone() async {
    await settle();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await settle();
  }

  test('iOS: an Android phone found later takes a slot an iPhone held',
      () async {
    await started(apple: true);
    final iphones = [phone(), phone()];
    for (final (i, p) in iphones.indexed) {
      advertiseIphone(p, 'i$i');
    }
    await holdsDone();
    expect(iphones.map((p) => p.connects), [1, 1]);
    final android = phone();
    advertiseAndroid(android, 'a');
    await holdsDone();
    expect(android.connects, 1,
        reason:
            'only a link this iPhone holds lets an Android phone reach it when locked');
    expect(iphones.where((p) => p.disconnects == 1), hasLength(1));
  });

  test(
      'iOS: a link opened for a message becomes the held one when a slot frees up',
      () async {
    final t = await started(apple: true, config: _fast);
    final a = phone(), b = phone(), c = phone();
    for (final (p, u) in [(a, 'a'), (b, 'b'), (c, 'c')]) {
      advertiseAndroid(p, u); // a and b are held; c is seen last
      await settle();
      now = now.add(const Duration(seconds: 1));
    }
    await holdsDone();
    expect([a.connects, b.connects, c.connects], [1, 1, 0]);
    expect(await t.broadcast(message('x')), hasLength(3)); // opens a link to c
    fbp.drop(a.id); // a walks away
    await holdsDone();
    now = now.add(const Duration(
        minutes: 2)); // c's link is idle for longer than a message link lives
    final starts = fbp.scanStarts.length;
    // The tick that renews the scan has closed idle links just before.
    await eventually(() => fbp.scanStarts.length > starts,
        what: 'housekeeping ran');
    expect(c.connects, 1, reason: 'the open link was kept, not reopened');
    expect(c.disconnects, 0,
        reason: 'held links are not closed for being idle');
  });

  test('iOS: a phone seen under a new address is not held twice', () async {
    await started(apple: true);
    final first = phone();
    advertiseAndroid(first, 'p');
    await holdsDone();
    expect(first.connects, 1);
    final rotated = phone(); // the same phone after an address rotation
    advertiseAndroid(rotated, 'p');
    await holdsDone();
    expect(rotated.connects, 0);
  });

  test(
      'iOS: a phone in range that is not held stays a target (a scan reports it once)',
      () async {
    final t = await started(apple: true, config: _fast);
    final peers = [for (var i = 0; i < 3; i++) phone()];
    void advertiseAll() {
      for (final (i, p) in peers.indexed) {
        advertiseAndroid(p, 'p$i');
      }
    }

    advertiseAll();
    await settle();
    for (var i = 0; i < 3; i++) {
      now = now.add(const Duration(minutes: 1));
      final starts = fbp.scanStarts.length;
      await eventually(() => fbp.scanStarts.length > starts,
          what: 'scan renewed');
      advertiseAll(); // still in range: reported again only by a new scan
      await settle();
    }
    expect(
        await t
            .broadcast(message('TAHLİYE', priority: MessagePriority.critical)),
        hasLength(3),
        reason: 'two are held; the third must not drop out after two minutes');
  });

  test(
      'iOS: a scan that failed to start is started again by the housekeeping tick',
      () async {
    fbp.scanError = 'Bluetooth is busy';
    final t = await started(apple: true, config: _fast);
    expect(t.status.discovering, isFalse);
    fbp.scanError = null;
    await eventually(() => t.status.discovering,
        what: 'scan started by a tick');
  });

  test('start() is not undone a second later by the adapter\'s first report',
      () async {
    await started(); // Bluetooth already on; the peripheral is still coming up
    // Longer than the settle delay after which "adapter on" re-establishes.
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(native.map((c) => c.method), ['start'],
        reason:
            'a stop/start here would tear down an advertiser still coming up');
  });

  test(
      'Bluetooth off and on: peers that failed meanwhile are tried again at once',
      () async {
    final t = await started();
    final a = phone()..acceptWrites = false;
    advertiseAndroid(a, 'a');
    await settle();
    expect(await t.broadcast(message('1')),
        isEmpty); // at the edge of range: backed off
    a.acceptWrites = true;
    fbp.setAdapter(on: false); // airplane mode
    await settle();
    expect(await t.broadcast(message('2')), isEmpty);
    fbp.setAdapter(on: true);
    // The stack settles for a second after power-on, then the transport is
    // re-established. Back-offs last 30 s on this clock: only clearing them
    // lets the routine message through.
    var got = <String>{};
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (got.isEmpty && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      got = await t.broadcast(message('3'));
    }
    expect(got, {_tokens.of('a')});
  });

  test('iOS: no hold is attempted while Bluetooth is off', () async {
    await started(apple: true, config: _fast);
    final a = phone();
    advertiseAndroid(a, 'a');
    await holdsDone();
    expect(a.connects, 1);
    final b = phone();
    advertiseAndroid(b, 'b');
    await holdsDone();
    fbp.setAdapter(on: false);
    await Future<void>.delayed(
        const Duration(milliseconds: 150)); // housekeeping runs
    expect(fbp.log.where((l) => l.startsWith('connect')), hasLength(2),
        reason: 'every attempt would fail and back the peer off');
  });

  test('stop() during the identity write leaves no link behind', () async {
    final t = await started();
    final a = phone();
    advertiseAndroid(a, 'a');
    await settle();
    a.beforeWrite = () async {
      a.beforeWrite = null;
      await t.stop(); // the app stops the mesh while the link is being set up
    };
    expect(await t.broadcast(message('x')), isEmpty);
    await settle();
    expect(a.disconnects, 1,
        reason: 'stop() did not know this link yet: nobody else closes it');
  });

  test(
      'Android tracking: the tracked iPhone holding a link to us is linked back and measured',
      () async {
    final t = await started();
    final tracked = phone()..rssi = -66, other = phone();
    for (final (p, u) in [(tracked, 'i'), (other, 'j')]) {
      await fromNative('onBleConnected', {'deviceId': p.id});
      await fromNative('onBleData',
          {'deviceId': p.id, 'data': Uint8List.fromList(identityOf(u))});
    }
    await settle();
    final rssi = <int?>[];
    t.sightings
        .where((s) => s.token == _tokens.of('i'))
        .listen((s) => rssi.add(s.rssi));
    t.setTracking(true, token: _tokens.of('i'));
    // A read per second: the first tick opens the link back, the next reads it.
    await eventually(() => rssi.contains(-66), what: 'tracked iPhone measured');
    await Future<void>.delayed(
        const Duration(milliseconds: 1100)); // one more round
    t.setTracking(false);
    expect(tracked.connects, 1);
    expect(other.connects, 0,
        reason: 'only the phone being searched for is woken');
  });

  test('tracking one peer measures only its link', () async {
    final t = await started();
    final a = phone(), b = phone();
    advertiseIphone(a, 'a');
    advertiseIphone(b, 'b');
    await settle();
    expect(await t.broadcast(message('x')), hasLength(2)); // links to both
    t.setTracking(true, token: _tokens.of('a'));
    await eventually(() => a.rssiReads > 0, what: 'tracked link measured');
    t.setTracking(false);
    expect(b.rssiReads, 0);
  });

  test(
      'flutter_blue_plus is not asked to stop a scan that is not running (it logs each time)',
      () async {
    final complaints = <String>[];
    final sub = FlutterBluePlusPlatform.logs
        .where((line) => line.contains('already stopped'))
        .listen(complaints.add);
    addTearDown(sub.cancel);

    // The first scan window, a radio job in and after it, and the end.
    final t = await started();
    final peer = phone();
    advertiseAndroid(peer, 'peer');
    await settle();
    await t.broadcast(message('one'));
    await t.broadcast(message('two'));
    await t.stop();
    await settle();

    expect(peer.writes, isNotEmpty, reason: 'the radio jobs did run');
    expect(complaints, isEmpty);
  });

  test(
      'a UUID Android could not advertise is refused when the transport is created',
      () {
    for (final bad in [
      'ffe0',
      '',
      '6e400001b5a3f393e0a9e50e24dcca9e',
      '6e400001-b5a3-f393-e0a9-e50e24dcca9',
      'not-a-uuid',
    ]) {
      for (final c in [
        MeshConfig(bleServiceUuid: bad),
        MeshConfig(bleTxCharUuid: bad),
      ]) {
        expect(
            () => BleTransport(c, MeshCodec(c), _tokens), throwsArgumentError,
            reason: '"$bad"');
      }
    }
    const upper =
        MeshConfig(bleServiceUuid: '6E400001-B5A3-F393-E0A9-E50E24DCCA9E');
    BleTransport(upper, MeshCodec(upper), _tokens);
  });

  test(
      'a round with more targets than links does not evict the targets it has yet to reach',
      () async {
    // A clock that moves with every reading: "least recently used" must mean something.
    final t = BleTransport(_config, MeshCodec(_config), _tokens,
        clock: () => now = now.add(const Duration(milliseconds: 1)));
    transports.add(t);
    await t.start(userId: 'me');
    final peers = [for (var i = 0; i < 6; i++) phone()];
    for (final (i, p) in peers.indexed) {
      advertiseAndroid(p, 'p$i');
    }
    await settle();
    expect(await t.broadcast(message('1')), hasLength(6));
    for (var round = 2; round <= 5; round++) {
      final before = fbp.log.where((l) => l.startsWith('connect')).length;
      expect(await t.broadcast(message('$round')), hasLength(6));
      final connects =
          fbp.log.where((l) => l.startsWith('connect')).length - before;
      // Two targets have no link; one more when the round starts with one of them.
      expect(connects, lessThanOrEqualTo(3),
          reason: 'not a cascade of reconnects');
    }
  });

  test(
      'a sighting dated in the future (the clock was set back) is not a fresh one',
      () async {
    final t = await started();
    final a = phone();
    advertiseAndroid(a, 'a');
    await settle();
    now = now.subtract(const Duration(minutes: 10)); // the clock is corrected
    expect(await t.broadcast(message('x')), isEmpty,
        reason: 'otherwise a phone that left stays a target for 12 minutes');
  });

  test(
      'a peripheral the stack never reports up counts as failed and is retried',
      () async {
    BleTransport quick() {
      final t = BleTransport(_config, MeshCodec(_config), _tokens,
          clock: () => now,
          peripheralDeadline: const Duration(milliseconds: 50));
      transports.add(t);
      return t;
    }

    final silent = quick();
    await silent.start(userId: 'me'); // the native start answers, then nothing
    expect(silent.status.advertiseFailed, isFalse, reason: 'still starting');
    await eventually(() => silent.status.advertiseFailed,
        what: 'deadline passed');
    expect(silent.peripheralRetryPending, isTrue);
    await silent.dispose();
    transports.remove(silent);

    final fine = quick();
    await fine.start(userId: 'me');
    await fromNative(
        'onPeripheralState', {'advertising': true, 'serving': true});
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(fine.status.advertiseFailed, isFalse);
    expect(fine.status.discoverable, isTrue);
  });

  test(
      'an alarm goes over the address that answers when a phone is known under two',
      () async {
    final t = await started();
    // The phone holds a link to us from an address that no longer answers,
    // and advertises from another.
    final dead = phone()..reachable = false;
    final live = phone();
    await fromNative('onBleConnected', {'deviceId': dead.id});
    await fromNative('onBleData',
        {'deviceId': dead.id, 'data': Uint8List.fromList(identityOf('p'))});
    advertiseAndroid(live, 'p');
    await settle();
    expect(await t.broadcast(message('rutin')), isEmpty,
        reason: 'the link it holds is tried first, and fails');
    expect(
        await t
            .broadcast(message('TAHLİYE', priority: MessagePriority.critical)),
        {_tokens.of('p')},
        reason: 'not the address in back-off while another one is fresh');
    expect(live.writes, isNotEmpty);
  });

  test('stop() takes the peripheral down before it closes the links', () async {
    final t = await started();
    final peer = phone();
    advertiseAndroid(peer, 'p');
    await settle();
    expect(await t.broadcast(message('x')), hasLength(1));
    int? closedAtStop;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'stop') closedAtStop ??= peer.disconnects;
      return call.method == 'start' ? true : null;
    });
    await t.stop();
    expect(closedAtStop, 0,
        reason: 'closing links takes seconds: nothing may be acknowledged '
            'or connect to this phone meanwhile');
    expect(peer.disconnects, 1);
  });

  test('a frame whose second half arrives while stop() runs is not lost',
      () async {
    final t = await started();
    final got = <String>[];
    t.messages.listen((m) => got.add(m.payload));
    final frame =
        MeshCodec(_config).encode(message('yarım', from: 'x'), now: now);
    final half = frame.length ~/ 2;
    const id = 'CENTRAL-2';
    await fromNative('onBleData',
        {'deviceId': id, 'data': Uint8List.sublistView(frame, 0, half)});

    final serving = Completer<void>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'stop') await serving.future;
      return call.method == 'start' ? true : null;
    });
    final stopped = t.stop();
    await settle(); // the peripheral still serves: its stop has not returned
    await fromNative('onBleData',
        {'deviceId': id, 'data': Uint8List.sublistView(frame, half)});
    serving.complete();
    await stopped;
    expect(got, ['yarım'],
        reason: 'the sender was told that both halves arrived');
  });

  test(
      'a central that connects while the transport stops is gone after the next start',
      () async {
    for (final hops in [0, 2, 4, 8]) {
      final t = await started(config: _fast);
      final peer = phone();
      advertiseAndroid(peer, 'p');
      await settle();
      // An open link: stopping takes a while.
      expect(await t.broadcast(message('x')), hasLength(1));
      final ghost = address();
      final stopping = t.stop();
      for (var i = 0; i < hops; i++) {
        await Future<void>.value();
      }
      await fromNative('onBleConnected', {'deviceId': ghost});
      await fromNative('onBleData',
          {'deviceId': ghost, 'data': Uint8List.fromList(identityOf('g'))});
      await stopping;

      final seen = <String?>[];
      final sub = t.sightings.listen((s) => seen.add(s.token));
      await t.start(userId: 'me');
      await Future<void>.delayed(const Duration(milliseconds: 180)); // ticks
      await sub.cancel();
      expect(seen, isNot(contains(_tokens.of('g'))),
          reason: 'connected $hops microtasks into stop()');
      await t.stop();
    }
  });

  test('a peripheral report that arrives after stop() changes nothing',
      () async {
    final t = await started();
    await fromNative(
        'onPeripheralState', {'advertising': true, 'serving': true});
    expect(t.status.discoverable, isTrue);
    await t.stop();
    await fromNative(
        'onPeripheralState', {'advertising': true, 'serving': true});
    expect(t.isActive, isFalse);
    expect(t.status.discoverable, isFalse);
  });

  test(
      'a mesh created while the previous one still lets go of the radio starts after it',
      () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const config = MeshConfig(persistData: false);
    final first = MeshNetwork(config: config);
    await first.start(userId: 'me', userName: 'Me');

    final gate = Completer<void>();
    final calls = <String>[];
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call.method);
      if (call.method == 'stop') await gate.future; // closing takes a while
      return call.method == 'start' ? true : null;
    });
    final gone = first.dispose(); // not awaited, as in a State.dispose
    final second = MeshNetwork(config: config);
    addTearDown(second.dispose);
    final up = second.start(userId: 'me', userName: 'Me');
    await settle();
    expect(calls, ['stop'],
        reason: 'the new mesh waits: the old one still holds the radio');
    gate.complete();
    await gone;
    await up;
    expect(calls.where((m) => m == 'start' || m == 'stop'), ['stop', 'start']);
    await fromNative(
        'onPeripheralState', {'advertising': true, 'serving': true});
    expect(second.bleStatus?.discoverable, isTrue,
        reason: 'it hears the native side: its handler was not taken away');
  });

  test('what another zone left half closed does not hold the next mesh back',
      () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const config = MeshConfig(persistData: false);
    final first = MeshNetwork(config: config);
    await first.start(userId: 'me', userName: 'Me');

    final stuck = Completer<void>();
    var held = false;
    messenger.setMockMethodCallHandler(_channel, (call) async {
      if (call.method == 'stop' && !held) {
        held = true;
        await stuck.future;
      }
      return call.method == 'start' ? true : null;
    });
    // As after a widget test: the zone it ran in runs nothing any more.
    final gone = runZoned(first.dispose);
    final second = MeshNetwork(config: config);
    await second
        .start(userId: 'me', userName: 'Me')
        .timeout(const Duration(seconds: 2));
    expect(second.isRunning, isTrue);

    await second.dispose();
    stuck.complete(); // nothing of this test runs on into the next one
    await gone;
  });

  test(
      'a predecessor that never lets go holds the next mesh back ten seconds, no longer',
      () {
    fakeAsync((async) {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const config = MeshConfig(persistData: false);
      final first = MeshNetwork(config: config);
      first.start(userId: 'me', userName: 'Me');
      async.elapse(const Duration(seconds: 1));
      expect(first.isRunning, isTrue);

      var held = false;
      messenger.setMockMethodCallHandler(_channel, (call) {
        if (call.method == 'stop' && !held) {
          held = true;
          return Completer<Object?>().future; // never answered
        }
        return Future<Object?>.value(call.method == 'start' ? true : null);
      });
      first.dispose();
      final second = MeshNetwork(config: config);
      second.start(userId: 'me', userName: 'Me');
      async.elapse(const Duration(seconds: 9));
      expect(second.isRunning, isFalse, reason: 'it waits for the radio');
      async.elapse(const Duration(seconds: 2));
      expect(second.isRunning, isTrue, reason: 'but not for ever');
      second.dispose();
      async.elapse(const Duration(seconds: 1));
    });
  });

  test(
      'a transport that is disposed leaves the native side to one started after it',
      () async {
    final old = await started();
    final next = await started();
    await old.dispose();
    transports.remove(old);
    await fromNative(
        'onPeripheralState', {'advertising': true, 'serving': true});
    expect(next.status.discoverable, isTrue,
        reason: 'it still hears the native side');
  });

  test('dispose completes although a listener of a Bluetooth stream is paused',
      () async {
    final mesh = MeshNetwork(config: const MeshConfig(persistData: false));
    await mesh.start(userId: 'me', userName: 'Me');
    for (final s in [
      mesh.onBleStatusChanged.listen((_) {}),
      mesh.onDeviceSighted.listen((_) {}),
      mesh.onActiveTransportsChanged.listen((_) {}),
    ]) {
      s.pause();
    }
    await mesh.dispose().timeout(const Duration(seconds: 2));
    expect(mesh.isRunning, isFalse);
  });

  test('a setup answer learned in one zone is there for the next', () async {
    BleTransport.resetSetupCheck();
    addTearDown(BleTransport.resetSetupCheck);
    // As in a widget test: its zone runs nothing once the test has ended.
    fakeAsync((async) {
      BleTransport.setupProblem();
      async.flushMicrotasks();
    });
    expect(
        await BleTransport.setupProblem().timeout(const Duration(seconds: 2)),
        isNull);
    expect(native.where((c) => c.method == 'setupProblem'), hasLength(1),
        reason: 'asked once: the answer cannot change while the app runs');
  });

  group('the app takes the scanner (withScannerReleased)', () {
    test(
        'the mesh neither starts nor stops a scan meanwhile, still sends, and resumes afterwards',
        () async {
      final t = await started(config: _fast);
      await fromNative(
          'onPeripheralState', {'advertising': true, 'serving': true});
      final a = phone();
      advertiseAndroid(a, 'a');
      await settle();
      expect(t.status.discovering, isTrue);

      final appDone = Completer<void>();
      var entered = false;
      final result = t.withScannerReleased(() async {
        entered = true;
        await appDone.future;
        return 7;
      });
      await eventually(() => entered, what: 'the app got the scanner');
      expect(fbp.scanning, isFalse,
          reason: 'the mesh scan is stopped before the app runs');
      expect(t.status.discovering, isFalse, reason: 'the status says so');
      expect(t.status.discoverable, isTrue,
          reason: 'others still reach this phone');

      await FlutterBluePlus.startScan(); // the app looks for its own device
      final starts = fbp.scanStarts.length;
      final stops = fbp.scanStops;
      now = now.add(const Duration(seconds: 10)); // past the scan-start spacing
      await Future<void>.delayed(
          const Duration(milliseconds: 250)); // several housekeeping ticks
      expect(await t.broadcast(message('x')), {_tokens.of('a')},
          reason: 'known peers are still written to');
      expect(fbp.scanStarts, hasLength(starts),
          reason: 'no mesh scan under the app\'s');
      expect(fbp.scanStops, stops,
          reason: 'the app\'s scan is not the mesh\'s to stop');
      expect(fbp.scanning, isTrue);

      await FlutterBluePlus.stopScan();
      appDone.complete();
      expect(await result, 7);
      await eventually(() => fbp.scanning && t.status.discovering,
          what: 'discovery resumes');
    });

    test(
        'overlapping holds: discovery resumes when the last ends, also after an error',
        () async {
      final t = await started();
      final first = Completer<void>();
      final a = t.withScannerReleased(() => first.future);
      await expectLater(
          t.withScannerReleased<void>(
              () async => throw StateError('the app failed')),
          throwsStateError);
      await settle();
      expect(fbp.scanning, isFalse, reason: 'the first hold is still open');
      now = now.add(const Duration(seconds: 10));
      first.complete();
      await a;
      await eventually(() => fbp.scanning, what: 'discovery resumes');
    });

    test(
        'stop() during a hold leaves the app\'s scan running; nothing restarts afterwards',
        () async {
      final t = await started();
      final appDone = Completer<void>();
      final hold = t.withScannerReleased(() => appDone.future);
      await settle();
      await FlutterBluePlus.startScan();
      await t.stop();
      expect(fbp.scanning, isTrue, reason: 'the app\'s scan');
      final starts = fbp.scanStarts.length;
      appDone.complete();
      await hold;
      await settle();
      expect(fbp.scanStarts, hasLength(starts),
          reason: 'a stopped mesh does not scan');
      await FlutterBluePlus.stopScan();
    });

    test('on a mesh that is not running it only runs the action', () async {
      final t =
          BleTransport(_config, MeshCodec(_config), _tokens, clock: () => now);
      transports.add(t);
      expect(await t.withScannerReleased(() async => 1), 1);
      expect(fbp.scanStarts, isEmpty);
      expect(fbp.scanStops, 0);
    });

    test('a mesh started during a hold begins discovery when the hold ends',
        () async {
      final t =
          BleTransport(_config, MeshCodec(_config), _tokens, clock: () => now);
      transports.add(t);
      final appDone = Completer<void>();
      final hold = t.withScannerReleased(() => appDone.future);
      await t.start(userId: 'me');
      await settle();
      expect(fbp.scanStarts, isEmpty);
      appDone.complete();
      await hold;
      await eventually(() => fbp.scanning, what: 'discovery starts');
    });
  });
}
