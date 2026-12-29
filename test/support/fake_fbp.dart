// A stand-in for the flutter_blue_plus platform layer: what the native
// plugins report to flutter_blue_plus's Dart side, driven by the test. Real
// flutter_blue_plus code runs on top of it (scan result list, connect,
// service discovery, writes, MTU, RSSI), so BleTransport is exercised the way
// it runs on a phone, minus the radio.
//
// flutter_blue_plus keeps static state and subscribes to the platform's
// streams once: install one instance for the whole test file and give every
// test its own device addresses.

import 'dart:async';

import 'package:flutter_blue_plus_platform_interface/flutter_blue_plus_platform_interface.dart';

/// A phone the fake radio can see and connect to.
class FakeDevice {
  FakeDevice(this.id,
      {this.mtu = 247, this.rssi = -60, this.reachable = true, this.service});

  final String id;
  int mtu;
  int rssi;

  /// Connect attempts succeed.
  bool reachable;

  /// Writes are accepted.
  bool acceptWrites = true;

  /// The mesh service (UUID, TX characteristic UUID) it publishes; null = none.
  (Guid, Guid)? service;

  /// Runs before a write is answered (e.g. to stop the transport mid-write).
  Future<void> Function()? beforeWrite;

  /// Every chunk written to it, in order.
  final writes = <List<int>>[];
  int connects = 0;
  int disconnects = 0;
  int rssiReads = 0;
}

final class FakeFbp extends FlutterBluePlusPlatform {
  final devices = <String, FakeDevice>{};

  final _adapter = StreamController<BmBluetoothAdapterState>.broadcast();
  final _scan = StreamController<BmScanResponse>.broadcast();
  final _conn = StreamController<BmConnectionStateResponse>.broadcast();
  final _services = StreamController<BmDiscoverServicesResult>.broadcast();
  final _written = StreamController<BmCharacteristicData>.broadcast();
  final _mtu = StreamController<BmMtuChangedResponse>.broadcast();
  final _rssi = StreamController<BmReadRssiResult>.broadcast();

  bool scanning = false;
  final scanStarts = <BmScanSettings>[];
  int scanStops = 0;

  /// When set, startScan fails with this message (e.g. Android's Location check).
  String? scanError;

  /// The order of radio operations, for checks like "no scan during a connect".
  final log = <String>[];

  /// Advertisements reported in the running scan. As in the native plugins
  /// (CoreBluetooth without AllowDuplicates, flutter_blue_plus_android's
  /// duplicate filter), an unchanged advertisement is reported once per
  /// scan unless the scan asked for continuous updates.
  final _reported = <String>{};
  bool _continuous = false;

  bool _adapterOn = true;

  void reset() {
    devices.clear();
    scanStarts.clear();
    scanStops = 0;
    scanError = null;
    log.clear();
    _reported.clear();
    setAdapter(on: true);
  }

  FakeDevice add(FakeDevice d) => devices[d.id] = d;

  /// Bluetooth is switched off or on. While off, scans and connects fail at
  /// once, as on a phone.
  void setAdapter({required bool on}) {
    if (_adapterOn == on) return;
    _adapterOn = on;
    // As flutter_blue_plus_darwin does: the new state first, then every
    // link is reported down.
    _adapter.add(BmBluetoothAdapterState(
        adapterState: on ? BmAdapterStateEnum.on : BmAdapterStateEnum.off));
    if (!on) {
      scanning = false;
      for (final id in devices.keys) {
        drop(id);
      }
    }
  }

  /// The device advertises (seen only while a scan runs, as on a phone).
  void advertise(
    String id, {
    List<Guid> services = const [],
    Map<Guid, List<int>> serviceData = const {},
    String? name,
    int? rssi,
  }) {
    if (!scanning) return;
    if (!_continuous && !_reported.add('$id $services $serviceData $name')) {
      return;
    }
    _scan.add(BmScanResponse(
      advertisements: [
        BmScanAdvertisement(
          remoteId: DeviceIdentifier(id),
          platformName: null,
          advName: name,
          connectable: true,
          txPowerLevel: null,
          appearance: null,
          manufacturerData: const {},
          serviceData: serviceData,
          serviceUuids: services,
          rssi: rssi ?? devices[id]?.rssi ?? -60,
        ),
      ],
      success: true,
      errorCode: 0,
      errorString: '',
    ));
  }

  /// The link to [id] drops (the peer walked away).
  void drop(String id) => _conn.add(BmConnectionStateResponse(
        remoteId: DeviceIdentifier(id),
        connectionState: BmConnectionStateEnum.disconnected,
        disconnectReasonCode: 8,
        disconnectReasonString: 'supervision timeout',
      ));

  // --- adapter -----------------------------------------------------------

  @override
  Future<bool> isSupported(BmIsSupportedRequest request) async => true;

  @override
  Future<BmBluetoothAdapterState> getAdapterState(
          BmBluetoothAdapterStateRequest request) async =>
      BmBluetoothAdapterState(
          adapterState:
              _adapterOn ? BmAdapterStateEnum.on : BmAdapterStateEnum.off);

  @override
  Stream<BmBluetoothAdapterState> get onAdapterStateChanged => _adapter.stream;

  @override
  Future<bool> setLogLevel(BmSetLogLevelRequest request) async => true;

  @override
  Future<bool> setOptions(BmSetOptionsRequest request) async => true;

  // --- scanning ----------------------------------------------------------

  @override
  Future<bool> startScan(BmScanSettings settings) async {
    final error = scanError;
    if (error != null) throw Exception(error);
    if (!_adapterOn) throw Exception('bluetooth must be turned on');
    scanning = true;
    _reported.clear();
    _continuous = settings.continuousUpdates;
    scanStarts.add(settings);
    log.add('scan+');
    return true;
  }

  @override
  Future<bool> stopScan(BmStopScanRequest request) async {
    if (scanning) log.add('scan-');
    scanning = false;
    scanStops++;
    return true;
  }

  @override
  Stream<BmScanResponse> get onScanResponse => _scan.stream;

  // --- links -------------------------------------------------------------

  @override
  Future<bool> connect(BmConnectRequest request) async {
    final id = request.remoteId.str;
    final d = devices[id];
    log.add('connect $id${scanning ? ' (scanning)' : ''}');
    if (!_adapterOn) throw Exception('bluetooth must be turned on');
    if (d == null || !d.reachable) {
      scheduleMicrotask(() => drop(id)); // the attempt fails
      return true;
    }
    d.connects++;
    scheduleMicrotask(() => _conn.add(BmConnectionStateResponse(
          remoteId: request.remoteId,
          connectionState: BmConnectionStateEnum.connected,
          disconnectReasonCode: null,
          disconnectReasonString: null,
        )));
    return true;
  }

  @override
  Future<bool> disconnect(BmDisconnectRequest request) async {
    final id = request.remoteId.str;
    devices[id]?.disconnects++;
    log.add('disconnect $id');
    scheduleMicrotask(() => drop(id));
    return true;
  }

  @override
  Stream<BmConnectionStateResponse> get onConnectionStateChanged =>
      _conn.stream;

  @override
  Stream<BmMtuChangedResponse> get onMtuChanged => _mtu.stream;

  @override
  Future<bool> discoverServices(BmDiscoverServicesRequest request) async {
    final d = devices[request.remoteId.str];
    final s = d?.service;
    // As on iOS: the negotiated MTU is known only some time after the
    // connection is up (here: once services are discovered), never at connect.
    if (d != null) {
      scheduleMicrotask(() => _mtu
          .add(BmMtuChangedResponse(remoteId: request.remoteId, mtu: d.mtu)));
    }
    scheduleMicrotask(() => _services.add(BmDiscoverServicesResult(
          remoteId: request.remoteId,
          services: [
            if (s != null)
              BmBluetoothService(
                remoteId: request.remoteId,
                primaryServiceUuid: null,
                serviceUuid: s.$1,
                characteristics: [
                  BmBluetoothCharacteristic(
                    remoteId: request.remoteId,
                    primaryServiceUuid: null,
                    serviceUuid: s.$1,
                    characteristicUuid: s.$2,
                    instanceId: 0,
                    descriptors: const [],
                    properties: BmCharacteristicProperties(
                      broadcast: false,
                      read: false,
                      writeWithoutResponse: true,
                      write: true,
                      notify: false,
                      indicate: false,
                      authenticatedSignedWrites: false,
                      extendedProperties: false,
                      notifyEncryptionRequired: false,
                      indicateEncryptionRequired: false,
                    ),
                  ),
                ],
              ),
          ],
          success: true,
          errorCode: 0,
          errorString: '',
        )));
    return true;
  }

  @override
  Stream<BmDiscoverServicesResult> get onDiscoveredServices => _services.stream;

  @override
  Future<bool> writeCharacteristic(BmWriteCharacteristicRequest request) async {
    final d = devices[request.remoteId.str];
    await d?.beforeWrite?.call();
    final ok = d != null && d.acceptWrites;
    if (ok) d.writes.add(List.of(request.value));
    log.add('write ${request.remoteId.str} ${request.value.length}');
    scheduleMicrotask(() => _written.add(BmCharacteristicData(
          remoteId: request.remoteId,
          primaryServiceUuid: request.primaryServiceUuid,
          serviceUuid: request.serviceUuid,
          characteristicUuid: request.characteristicUuid,
          instanceId: request.instanceId,
          value: request.value,
          success: ok,
          errorCode: ok ? 0 : 3,
          errorString: ok ? '' : 'write not permitted',
        )));
    return true;
  }

  @override
  Stream<BmCharacteristicData> get onCharacteristicWritten => _written.stream;

  @override
  Future<bool> readRssi(BmReadRssiRequest request) async {
    final d = devices[request.remoteId.str];
    d?.rssiReads++;
    scheduleMicrotask(() => _rssi.add(BmReadRssiResult(
          remoteId: request.remoteId,
          rssi: d?.rssi ?? -100,
          success: d != null,
          errorCode: d == null ? 1 : 0,
          errorString: '',
        )));
    return true;
  }

  @override
  Stream<BmReadRssiResult> get onReadRssi => _rssi.stream;
}
