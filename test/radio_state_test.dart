// MeshNetwork.radioState against a stand-in Bluetooth stack: the adapter
// state is reported, follows changes, and — the point of these tests — a
// subscription can always be cancelled, even while the state never changes
// (apps await the cancel when they reconfigure or shut down). Also the
// platform setup check that runs before Bluetooth is touched at all.

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_mesh_network/src/transport/ble_transport.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeBle extends FlutterBluePlusPlatform {
  _FakeBle({this.supported = true});

  final bool supported;
  BmAdapterStateEnum state = BmAdapterStateEnum.on;
  final _changes = StreamController<BmBluetoothAdapterState>.broadcast();

  void set(BmAdapterStateEnum s) {
    state = s;
    _changes.add(BmBluetoothAdapterState(adapterState: s));
  }

  /// How often the Bluetooth stack was touched at all (every use starts here).
  int supportChecks = 0;

  @override
  Future<bool> isSupported(BmIsSupportedRequest request) async {
    supportChecks++;
    return supported;
  }

  @override
  Future<BmBluetoothAdapterState> getAdapterState(
          BmBluetoothAdapterStateRequest request) async =>
      BmBluetoothAdapterState(adapterState: state);

  @override
  Stream<BmBluetoothAdapterState> get onAdapterStateChanged => _changes.stream;

  int turnOns = 0;

  // Android reports the outcome on a stream that stays open.
  final _turnOn = StreamController<BmTurnOnResponse>.broadcast();

  @override
  Stream<BmTurnOnResponse> get onTurnOnResponse => _turnOn.stream;

  @override
  Future<bool> turnOn(BmTurnOnRequest request) async {
    turnOns++;
    return false;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('flutter_mesh_network/ble');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  /// What the native setup check answers; `null` is a complete setup.
  String? problem;
  final nativeCalls = <String>[];

  setUp(() {
    problem = null;
    nativeCalls.clear();
    BleTransport.resetSetupCheck();
    messenger.setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call.method);
      return switch (call.method) {
        'setupProblem' => problem,
        'requestPermissions' => true,
        _ => null,
      };
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    BleTransport.resetSetupCheck();
  });

  test(
      'reports the adapter state, follows changes and cancels while nothing changes',
      () async {
    final ble = _FakeBle();
    FlutterBluePlusPlatform.instance = ble;
    final states = <RadioState>[];
    final sub = MeshNetwork.radioState.listen(states.add);
    await pumpEventQueue();
    expect(states, [RadioState.on]);

    ble.set(BmAdapterStateEnum.off);
    await pumpEventQueue();
    ble.set(BmAdapterStateEnum.unauthorized);
    await pumpEventQueue();
    expect(states, [RadioState.on, RadioState.off, RadioState.unauthorized]);

    // The adapter state is now stable: cancelling must still complete.
    await sub.cancel().timeout(const Duration(seconds: 2));
  });

  test('bluetoothState follows the adapter and cancels promptly too', () async {
    final ble = _FakeBle();
    FlutterBluePlusPlatform.instance = ble;
    final values = <bool>[];
    final sub = MeshNetwork.bluetoothState.listen(values.add);
    await pumpEventQueue();
    ble.set(
        BmAdapterStateEnum.on); // the plugin caches the last state across tests
    await pumpEventQueue();
    expect(values.last, isTrue);
    await sub.cancel().timeout(const Duration(seconds: 2));
  });

  test('no Bluetooth stack: reports unavailable and ends', () async {
    FlutterBluePlusPlatform.instance = _FakeBle(supported: false);
    expect(await MeshNetwork.radioState.toList(), [RadioState.unavailable]);
  });

  test(
      'a configuration that cannot work is refused when the network is created, and leaves nothing behind',
      () {
    expect(() => MeshNetwork(config: const MeshConfig(bleServiceUuid: 'ffe0')),
        throwsArgumentError);
    expect(
        () => MeshNetwork(
            config: const MeshConfig(
                serviceName: 'My_App',
                transports: {TransportType.ble, TransportType.nearby})),
        throwsArgumentError);
    expect(
        () => MeshNetwork(config: MeshConfig(networkKey: List.filled(16, 1))),
        throwsArgumentError);
    expect(
        () => MeshNetwork(config: const MeshConfig(messageTtl: Duration.zero)),
        throwsArgumentError);
    // BLE does not use the service name, and the one-instance rule was not
    // tripped by the failed attempts.
    final mesh = MeshNetwork(
        config: const MeshConfig(serviceName: 'My App', persistData: false));
    addTearDown(mesh.dispose);
  });

  test(
      'iOS without the Bluetooth usage description: start refuses, and Bluetooth is never touched',
      () async {
    final ble = _FakeBle();
    FlutterBluePlusPlatform.instance = ble;
    problem = 'Info.plist has no NSBluetoothAlwaysUsageDescription';
    final saysWhy = throwsA(isA<StateError>().having((e) => e.message,
        'message', contains('NSBluetoothAlwaysUsageDescription')));

    final mesh = MeshNetwork(config: const MeshConfig(persistData: false));
    addTearDown(mesh.dispose);
    await expectLater(mesh.start(userId: 'me', userName: 'Me'), saysWhy);
    expect(mesh.isRunning, isFalse);
    await expectLater(MeshNetwork.requestPermissions(), saysWhy);
    expect(await MeshNetwork.isBluetoothOn(), isFalse);
    expect(await MeshNetwork.radioState.toList(), [RadioState.unavailable]);
    expect(ble.supportChecks, 0,
        reason: 'iOS terminates the app at the first Bluetooth call');
    expect(nativeCalls, ['setupProblem'],
        reason: 'asked once, and nothing else was started');
  });

  test('a complete setup lets Bluetooth be used and permissions be asked for',
      () async {
    final ble = _FakeBle();
    FlutterBluePlusPlatform.instance = ble;
    expect(await BleTransport.setupProblem(), isNull);
    expect(await MeshNetwork.requestPermissions(), isTrue);
    expect(nativeCalls, ['setupProblem', 'requestPermissions']);
    final states = <RadioState>[];
    final sub = MeshNetwork.radioState.listen(states.add);
    await pumpEventQueue();
    ble.set(
        BmAdapterStateEnum.on); // the plugin caches the last state across tests
    await pumpEventQueue();
    expect(states.last, RadioState.on);
    expect(ble.supportChecks, greaterThan(0));
    await sub.cancel().timeout(const Duration(seconds: 2));
  });

  test(
      'requestBluetoothOn asks only on Android (iOS cannot; a request there leaves an orphaned wait)',
      () async {
    final ble = _FakeBle();
    FlutterBluePlusPlatform.instance = ble;
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    try {
      await MeshNetwork.requestBluetoothOn();
      expect(ble.turnOns, 0);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await MeshNetwork.requestBluetoothOn();
      expect(ble.turnOns, 1);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
