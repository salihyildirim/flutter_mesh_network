// MeshNetwork.radioState against a stand-in Bluetooth stack: the adapter
// state is reported, follows changes, and — the point of these tests — a
// subscription can always be cancelled, even while the state never changes
// (apps await the cancel when they reconfigure or shut down).

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';
import 'package:flutter_mesh_network/flutter_mesh_network.dart';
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

  @override
  Future<bool> isSupported(BmIsSupportedRequest request) async => supported;

  @override
  Future<BmBluetoothAdapterState> getAdapterState(BmBluetoothAdapterStateRequest request) async =>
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

  test('reports the adapter state, follows changes and cancels while nothing changes', () async {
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
    ble.set(BmAdapterStateEnum.on); // the plugin caches the last state across tests
    await pumpEventQueue();
    expect(values.last, isTrue);
    await sub.cancel().timeout(const Duration(seconds: 2));
  });

  test('no Bluetooth stack: reports unavailable and ends', () async {
    FlutterBluePlusPlatform.instance = _FakeBle(supported: false);
    expect(await MeshNetwork.radioState.toList(), [RadioState.unavailable]);
  });

  test('requestBluetoothOn asks only on Android (iOS cannot; a request there leaves an orphaned wait)',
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