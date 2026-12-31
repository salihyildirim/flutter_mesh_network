// NearbyTransport against a stand-in for its native side (Wi-Fi Aware on
// Android, MultipeerConnectivity on iOS): what it asks of the platform, how
// it reports being up or down, and that frames survive the trip as text.

import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_mesh_network/src/transport/nearby_transport.dart';
import 'package:flutter_test/flutter_test.dart';

const _channel = MethodChannel('flutter_mesh_network/nearby');
final _key = List.generate(32, (i) => (i * 5 + 3) % 256);
final _config = MeshConfig(
  networkKey: _key,
  serviceName: 'team-net',
  transports: const {TransportType.nearby},
  persistData: false,
);

MeshMessage _message(String id) => MeshMessage(
      id: id,
      senderId: 'a',
      senderName: 'A',
      type: MessageType.text,
      priority: MessagePriority.normal,
      payload: 'hello',
      createdAt: DateTime.now(),
      expiresAt: DateTime.now().add(const Duration(hours: 1)),
      visitedNodes: const ['a'],
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> native;
  late Map<String, Object?> answers;

  setUp(() {
    native = [];
    answers = {
      'isAvailable': true,
      'publish': true,
      'subscribe': true,
      'sendMessage': true,
      'getPeers': [
        {'id': 'b'},
        {'id': 'c'},
      ],
    };
    messenger.setMockMethodCallHandler(_channel, (call) async {
      native.add(call);
      return answers[call.method];
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  Future<void> fromNative(String method, Object? arguments) =>
      messenger.handlePlatformMessage(
          _channel.name,
          const StandardMethodCodec()
              .encodeMethodCall(MethodCall(method, arguments)),
          (_) {});

  Future<NearbyTransport> started() async {
    final t = NearbyTransport(_config, MeshCodec(_config));
    addTearDown(t.dispose);
    expect(await t.start(userId: 'me'), isTrue);
    return t;
  }

  test(
      'start publishes and subscribes under the service name, with the user id only',
      () async {
    final t = await started();
    expect(t.isActive, isTrue);
    expect(
        native.map((c) => c.method), ['isAvailable', 'publish', 'subscribe']);
    expect(native[1].arguments, {'serviceName': 'team-net', 'userId': 'me'});
    expect(native[2].arguments, {'serviceName': 'team-net'});
  });

  test('a device without the radio does not start, and nothing is published',
      () async {
    answers['isAvailable'] = false;
    final t = NearbyTransport(_config, MeshCodec(_config));
    addTearDown(t.dispose);
    expect(await t.start(userId: 'me'), isFalse);
    expect(t.isActive, isFalse);
    expect(native.map((c) => c.method), ['isAvailable']);
  });

  test(
      'stop ends everything natively with one call, and the transport reports down',
      () async {
    final t = await started();
    final activity = <bool>[];
    final sub = t.activity.listen(activity.add);
    native.clear();
    await t.stop();
    await pumpEventQueue();
    expect(native.map((c) => c.method), ['stop']);
    expect(t.isActive, isFalse);
    expect(activity, [false]);
    await sub.cancel();
  });

  test('the radio going away and coming back is followed', () async {
    final t = await started();
    final activity = <bool>[];
    final sub = t.activity.listen(activity.add);
    await fromNative('onAvailabilityChanged', false);
    expect(t.isActive, isFalse);
    expect(await t.broadcast(_message('m1')), isEmpty,
        reason: 'nothing is sent while down');
    await fromNative('onAvailabilityChanged', true);
    expect(t.isActive, isTrue,
        reason: 'the native side resumed discovery: sending works again');
    await pumpEventQueue();
    expect(activity, [false, true]);
    await sub.cancel();
  });

  test(
      'broadcast writes to each peer that has not seen the message and reports who accepted',
      () async {
    final t = await started();
    native.clear();
    answers['getPeers'] = [
      {'id': 'a'}, // already on the message's path
      {'id': 'b'},
      {'id': 'c'}, // already delivered
      {'id': 'd'},
    ];
    final accepted = await t.broadcast(_message('m2'), delivered: {'c'});
    expect(accepted, {'b', 'd'});
    final sends = native.where((c) => c.method == 'sendMessage').toList();
    expect(sends.map((c) => (c.arguments as Map)['peerId']), ['b', 'd']);
  });

  test('a peer that does not acknowledge is not counted as reached', () async {
    final t = await started();
    answers['sendMessage'] = false;
    expect(await t.broadcast(_message('m3')), isEmpty);
  });

  test('what one transport sends, another receives: sealed, as text', () async {
    final sender = await started();
    final receiver = NearbyTransport(_config, MeshCodec(_config));
    final got = <MeshMessage>[];
    final sub = receiver.messages.listen(got.add);
    native.clear();
    await sender.broadcast(_message('m4'));
    final data = (native.firstWhere((c) => c.method == 'sendMessage').arguments
        as Map)['data'] as String;
    expect(utf8.decode(base64.decode(data), allowMalformed: true),
        isNot(contains('hello')),
        reason: 'sealed with the network key');

    // The receiver's handler is the one registered last on the shared channel.
    expect(await receiver.start(userId: 'peer'), isTrue);
    await fromNative('onMessageReceived', data);
    await fromNative('onMessageReceived', 'not base64 !!');
    await fromNative('onMessageReceived', base64.encode([1, 2, 3]));
    await pumpEventQueue();
    expect(got.map((m) => m.id), ['m4']);
    expect(got.single.payload, 'hello');
    await sub.cancel();
    await receiver.dispose();
  });

  test(
      'a transport that is disposed leaves the native side to one started after it',
      () async {
    final old = await started(), next = await started();
    final seen = <String?>[];
    next.sightings.listen((s) => seen.add(s.userId));
    await old.dispose();
    await fromNative('onPeerDiscovered', {'id': 'b'});
    await pumpEventQueue();
    expect(seen, ['b'], reason: 'it still hears the native side');
  });

  test('discovery reports the peer by user id', () async {
    final t = await started();
    final seen = <PeerSighting>[];
    final sub = t.sightings.listen(seen.add);
    await fromNative('onPeerDiscovered', {'id': 'b'});
    await fromNative('onPeerDiscovered', {'id': ''});
    await fromNative('onPeerDiscovered', 'junk');
    await pumpEventQueue();
    expect(seen.map((s) => (s.transport, s.userId)),
        [(TransportType.nearby, 'b')]);
    await sub.cancel();
  });

  test(
      'a service name the platforms refuse is refused when the transport is created',
      () {
    for (final bad in ['My_App', '-app', 'app-', 'a--b', '123', '', 'my app']) {
      final c = MeshConfig(
          serviceName: bad, transports: const {TransportType.nearby});
      expect(() => NearbyTransport(c, MeshCodec(c)), throwsArgumentError,
          reason: '"$bad"');
    }
    const fine =
        MeshConfig(serviceName: 'my-app-2', transports: {TransportType.nearby});
    NearbyTransport(fine, MeshCodec(fine));
  });

  test('an incomplete platform setup makes start say what is missing',
      () async {
    answers['setupProblem'] =
        'Info.plist does not list _team-net._tcp under NSBonjourServices';
    final mesh = MeshNetwork(config: _config);
    addTearDown(mesh.dispose);
    await expectLater(
      mesh.start(userId: 'me', userName: 'Me'),
      throwsA(isA<StateError>()
          .having((e) => e.message, 'message', contains('NSBonjourServices'))),
    );
    expect(mesh.isRunning, isFalse);
    expect(native.map((c) => c.method), ['setupProblem'],
        reason: 'nothing was started');
    expect(native.single.arguments, {'serviceName': 'team-net'});
  });
}
