import 'dart:async';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import '../config.dart';
import '../logger.dart';
import '../models/device_sighting.dart';
import '../models/enums.dart';
import '../models/mesh_message.dart';
import '../protocol/codec.dart';
import '../protocol/frame.dart';
import '../protocol/peer_token.dart';
import 'radio_queue.dart';
import 'transport.dart';

/// BLE transport.
///
/// - **Central** (scan + GATT client, via `flutter_blue_plus`): finds peers
///   of this network and writes frames to them in MTU-sized chunks.
/// - **Peripheral** (advertising + GATT server, native code behind the
///   `flutter_mesh_network/ble` channel): announces this node's network tag
///   and token and passes every chunk written to it up here, where frames
///   are reassembled per sender. Native code never parses messages.
class BleTransport implements MeshTransport {
  BleTransport(this._config, this._codec, this._tokens)
      : _serviceGuid = Guid(_config.bleServiceUuid),
        _txGuid = Guid(_config.bleTxCharUuid);

  static const _channel = MethodChannel('flutter_mesh_network/ble');

  static const _adapterSettleDelay = Duration(seconds: 1);
  static const _connectTimeout = Duration(seconds: 5);

  /// Android's GATT client tops out around seven concurrent links.
  static const _maxLinks = 6;

  /// Sightings of one address closer than this are not reported again.
  static const _sightingGap = Duration(seconds: 2);

  /// Peers not seen for this long are no longer written to: a connect
  /// attempt to a phone that left costs a full timeout.
  static const _peerTimeout = Duration(minutes: 2);

  /// A peer that failed a write is left alone for a while (doubling up to
  /// [_maxBackoff]); otherwise one unresponsive phone — another network's,
  /// or one with a dead stack — stalls the radio for everyone.
  static const _firstBackoff = Duration(seconds: 30);
  static const _maxBackoff = Duration(minutes: 10);

  /// Android allows five scan starts per 30 s; beyond that scans silently
  /// return nothing for a while. Restarts are spaced out and coalesced.
  static const _minScanGap = Duration(seconds: 6);

  static const _maxPeers = 256;
  static const _maxReaders = 64;

  final MeshConfig _config;
  final MeshCodec _codec;
  final PeerTokens _tokens;
  final Guid _serviceGuid;
  final Guid _txGuid;

  final _messages = StreamController<MeshMessage>.broadcast();
  final _sightings = StreamController<PeerSighting>.broadcast();
  final _devices = StreamController<DeviceSighting>.broadcast();
  final _random = Random();

  /// Peers in range by BLE address (addresses rotate; tokens do not).
  final _peers = <String, _Peer>{};

  /// Addresses that failed a write, with the moment they may be tried again.
  final _backoff = <String, _Backoff>{};

  /// Open GATT links by address, kept between messages.
  final _links = <String, _PeerLink>{};

  /// Frame reassembly per writing central.
  final _readers = <String, FrameReader>{};

  final _radio = RadioQueue();

  /// Bumped by [stop]: work started before it stops at its next await.
  int _generation = 0;

  bool _deviceScan = false;
  bool _urgentDiscovery = false;
  Timer? _scanTimer;
  Timer? _scanRestart;
  DateTime? _lastScanStart;
  StreamSubscription<List<ScanResult>>? _scanSubscription;
  StreamSubscription<BluetoothAdapterState>? _adapterSub;
  BluetoothAdapterState _adapterState = BluetoothAdapterState.unknown;

  /// Discovery is wanted ([start] was called) vs. a scan actually running.
  bool _wantScan = false;
  int _radioBusy = 0;
  bool _serving = false;
  String? _userId;

  // [isActive]'s inputs report every change on [activity].
  bool _scanningNow = false;
  bool get _scanning => _scanningNow;
  set _scanning(bool value) {
    _scanningNow = value;
    _reportActivity();
  }

  bool _advertisingNow = false;
  bool get _advertising => _advertisingNow;
  set _advertising(bool value) {
    _advertisingNow = value;
    _reportActivity();
  }

  final _activity = StreamController<bool>.broadcast();
  bool _wasActive = false;

  void _reportActivity() {
    final now = isActive;
    if (now == _wasActive || _activity.isClosed) return;
    _wasActive = now;
    _activity.add(now);
  }

  // ---------------------------------------------------------------------------
  // MeshTransport
  // ---------------------------------------------------------------------------

  @override
  TransportType get type => TransportType.ble;

  /// Up only while a scan or the advertiser actually runs and the adapter
  /// is on.
  @override
  bool get isActive =>
      (_scanning || _advertising) && FlutterBluePlus.adapterStateNow == BluetoothAdapterState.on;

  @override
  Stream<bool> get activity => _activity.stream;

  @override
  Stream<MeshMessage> get messages => _messages.stream;

  @override
  Stream<PeerSighting> get sightings => _sightings.stream;

  /// Every advertisement while [setDeviceScan] is on (victim-device sweeps).
  Stream<DeviceSighting> get devices => _devices.stream;

  @override
  Future<bool> start({
    required String userId,
    required String userName,
    double? latitude,
    double? longitude,
  }) async {
    try {
      if (!await FlutterBluePlus.isSupported) {
        MeshLogger.ble('BLE not supported on this device');
        return false;
      }
    } catch (e) {
      MeshLogger.error('BLE', 'BLE unavailable (${e.runtimeType})');
      return false;
    }
    _userId = userId;
    _channel.setMethodCallHandler(_onNative);

    // Advertising and the GATT server die with the adapter and never come
    // back on their own (airplane mode, manual toggle): watch the adapter
    // and re-establish them.
    _adapterSub ??= FlutterBluePlus.adapterState.listen(_onAdapterState,
        onError: (Object e) => MeshLogger.error('BLE', 'Adapter state unavailable (${e.runtimeType})'));

    await _startScanning();
    await _startPeripheral();
    MeshLogger.ble('BLE active (scan: $_scanning, advertise: $_advertising)');
    return isActive;
  }

  /// See `MeshNetwork.requestPermissions`.
  static Future<bool> requestPermissions({bool nearby = false}) async {
    try {
      return await _channel.invokeMethod<bool>('requestPermissions', {'nearby': nearby}) ?? false;
    } on MissingPluginException {
      return true; // no native side (tests, desktop): nothing to ask for
    } catch (e) {
      MeshLogger.error('BLE', 'Permission request failed (${e.runtimeType})');
      return false;
    }
  }

  @override
  Future<Set<String>> broadcast(MeshMessage message, {Set<String> delivered = const {}}) async {
    final now = DateTime.now();
    final route = {for (final id in message.visitedNodes) _tokens.of(id)};
    final targets = [
      for (final e in _peers.entries)
        if (now.difference(e.value.lastSeen) < _peerTimeout &&
            !route.contains(e.value.token) &&
            !delivered.contains(e.value.key(e.key)) &&
            !_backedOff(e.key, now))
          e.key,
    ]..shuffle(_random); // relays reach different peers first: faster spread
    if (targets.isEmpty) return const {};

    final frame = _codec.encode(message, now: now);
    final generation = _generation;
    return _radio.run(message.priority.index, () => _withScanPaused(() async {
          final accepted = <String>{};
          for (final address in targets) {
            if (generation != _generation) break;
            if (await _sendFrame(address, frame, generation)) {
              accepted.add(_peers[address]?.key(address) ?? '?$address');
            }
          }
          return accepted;
        }));
  }

  @override
  Future<void> updateLocation(double latitude, double longitude) async {
    // Positions travel inside (sealable) messages, never in advertisements.
  }

  @override
  void setUrgentDiscovery(bool urgent) {
    if (_urgentDiscovery == urgent) return;
    _urgentDiscovery = urgent;
    if (_wantScan) _performScan();
  }

  /// Toggles sweep mode: every advertisement — mesh or not — is reported
  /// on [devices], with continuous RSSI updates.
  void setDeviceScan(bool enabled) {
    if (_deviceScan == enabled) return;
    _deviceScan = enabled;
    if (_wantScan) _performScan();
  }

  @override
  Future<void> stop() async {
    _generation++;
    _wantScan = false;
    _scanning = false;
    _scanTimer?.cancel();
    _scanTimer = null;
    _scanRestart?.cancel();
    _scanRestart = null;
    await _scanSubscription?.cancel();
    _scanSubscription = null;
    await _adapterSub?.cancel();
    _adapterSub = null;
    _adapterState = BluetoothAdapterState.unknown;
    _advertising = false;
    _serving = false;
    _urgentDiscovery = false;
    _peers.clear();
    _backoff.clear();
    _readers.clear();
    try {
      await FlutterBluePlus.stopScan();
    } catch (_) {}
    await _closeAllLinks();
    try {
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
    MeshLogger.ble('BLE stopped');
  }

  @override
  Future<void> dispose() async {
    await stop();
    _channel.setMethodCallHandler(null);
    await _messages.close();
    await _sightings.close();
    await _devices.close();
    await _activity.close();
  }

  // ---------------------------------------------------------------------------
  // Central — scanning
  // ---------------------------------------------------------------------------

  Future<void> _startScanning() async {
    if (_wantScan) return;
    _wantScan = true;
    await _scanNow();
    _scanTimer = Timer.periodic(_config.bleRescanInterval, (_) {
      // A continuous scan (sweep or pending delivery) is left running; a
      // scan that failed to start is tried again.
      if (_scanning && (_deviceScan || _urgentDiscovery) && FlutterBluePlus.isScanningNow) return;
      _performScan();
    });
  }

  /// Starts (or restarts) a scan window, no sooner than [_minScanGap] after
  /// the previous start; several requests in that gap become one.
  void _performScan() {
    if (!_wantScan) return;
    _scanRestart?.cancel();
    final last = _lastScanStart;
    final wait = last == null ? Duration.zero : _minScanGap - DateTime.now().difference(last);
    if (wait <= Duration.zero) {
      unawaited(_scanNow());
    } else {
      _scanRestart = Timer(wait, () => unawaited(_scanNow()));
    }
  }

  /// Returns whether a scan is running afterwards.
  Future<bool> _scanNow() async {
    // Radio work in progress: its finally re-arms discovery.
    if (!_wantScan || _radioBusy > 0) return _scanning;
    final generation = _generation;
    _lastScanStart = DateTime.now();
    try {
      await FlutterBluePlus.stopScan();
      await _scanSubscription?.cancel();
      if (generation != _generation) return false;
      _scanSubscription = FlutterBluePlus.scanResults.listen(
        (results) {
          for (final r in results) {
            _onScanResult(r);
          }
        },
        onError: (Object e) {
          _scanning = false;
          MeshLogger.error('BLE', 'Scan failed (${e.runtimeType})');
        },
      );
      // Discovery normally uses cheap windows. Sweeps and undelivered
      // traffic keep the radio open: a peer must be caught the moment it
      // appears, not at the next window.
      final keepOpen = _deviceScan || _urgentDiscovery;
      await FlutterBluePlus.startScan(
        // A service filter keeps Android scanning with the screen off;
        // sweeps need everything.
        withServices: _deviceScan ? const [] : [_serviceGuid],
        timeout: keepOpen ? null : _config.bleScanDuration,
        continuousUpdates: _deviceScan,
      );
      if (generation != _generation) {
        await FlutterBluePlus.stopScan();
        return false;
      }
      _scanning = true;
    } catch (e) {
      _scanning = false;
      MeshLogger.error('BLE', 'Scan start failed (${e.runtimeType})');
    }
    return _scanning;
  }

  void _onScanResult(ScanResult result) {
    final adv = result.advertisementData;
    final serviceData = adv.serviceData[_serviceGuid];
    final parsed = PeerTokens.parse(name: adv.advName, serviceData: serviceData);
    final isPeer = adv.serviceUuids.contains(_serviceGuid) || serviceData != null || parsed != null;
    final address = result.device.remoteId.str;
    final now = DateTime.now();

    if (_deviceScan && !_devices.isClosed) {
      _devices.add(DeviceSighting(
        id: address,
        name: adv.advName,
        rssi: result.rssi,
        isMeshPeer: isPeer,
        timestamp: now,
      ));
    }
    if (!isPeer) return;
    // Another network on the same UUID (another team, another app) is not
    // a peer: writing to it would only feed a black hole.
    if (parsed != null && parsed.net != _tokens.netTag) return;
    final token = parsed?.token;
    if (token != null && token == _tokens.of(_userId ?? '')) return;

    final known = _peers[address];
    if (known != null &&
        known.token == (token ?? known.token) &&
        now.difference(known.lastSeen) < _sightingGap) {
      return;
    }
    if (token != null) {
      // The same phone under a fresh (rotated) address: forget the old one.
      _peers.removeWhere((a, p) => a != address && p.token == token);
    }
    _peers[address] = _Peer(token ?? known?.token, now);
    if (_peers.length > _maxPeers) _prunePeers(now);
    if (!_sightings.isClosed) {
      _sightings.add(PeerSighting(
        transport: TransportType.ble,
        token: token ?? known?.token,
        rssi: result.rssi,
      ));
    }
  }

  void _prunePeers(DateTime now) {
    _peers.removeWhere((_, p) => now.difference(p.lastSeen) >= _peerTimeout);
    _backoff.removeWhere((_, b) => !b.until.isAfter(now));
    while (_peers.length > _maxPeers) {
      _peers.remove(_peers.keys.first);
    }
  }

  // ---------------------------------------------------------------------------
  // Central — writing
  // ---------------------------------------------------------------------------

  /// Android cannot scan and connect well at once: connects made during an
  /// active scan crawl or time out. Radio work runs with discovery paused,
  /// and discovery resumes once no radio work is left.
  Future<T> _withScanPaused<T>(Future<T> Function() action) async {
    _radioBusy++;
    _scanRestart?.cancel();
    try {
      await FlutterBluePlus.stopScan();
    } catch (e) {
      MeshLogger.error('BLE', 'Could not pause scan (${e.runtimeType})');
    }
    try {
      return await action();
    } finally {
      _radioBusy--;
      if (_wantScan && _radioBusy == 0) _performScan();
    }
  }

  bool _backedOff(String address, DateTime now) {
    final b = _backoff[address];
    return b != null && b.until.isAfter(now);
  }

  Future<bool> _sendFrame(String address, Uint8List frame, int generation) async {
    final hadLink = _links.containsKey(address);
    var ok = await _write(address, frame, generation);
    // A kept-open link can die silently between messages; one fresh
    // attempt costs far less than waiting for the next retry.
    if (!ok && hadLink && generation == _generation) ok = await _write(address, frame, generation);
    if (ok) {
      _backoff.remove(address);
    } else {
      final previous = _backoff[address];
      final wait = previous == null
          ? _firstBackoff
          : Duration(milliseconds: min(previous.wait.inMilliseconds * 2, _maxBackoff.inMilliseconds));
      _backoff[address] = _Backoff(DateTime.now().add(wait), wait);
    }
    return ok;
  }

  Future<bool> _write(String address, Uint8List frame, int generation) async {
    if (generation != _generation) return false;
    try {
      final link = _links[address] ?? await _openLink(address, generation);
      link.lastUsed = DateTime.now();
      for (var i = 0; i < frame.length; i += link.chunkSize) {
        if (generation != _generation) return false;
        final end = min(i + link.chunkSize, frame.length);
        await link.tx.write(Uint8List.sublistView(frame, i, end), withoutResponse: false);
      }
      return true;
    } catch (e) {
      MeshLogger.error('BLE', 'Write failed (${e.runtimeType})');
      await _closeLink(address);
      return false;
    }
  }

  /// Opens a GATT link and keeps it: reconnecting per message costs
  /// seconds, which an SOS or a siren-stop cannot afford.
  Future<_PeerLink> _openLink(String address, int generation) async {
    final device = BluetoothDevice.fromId(address);
    // flutter_blue_plus negotiates the MTU right after connecting (Android);
    // iOS reports the negotiated value itself.
    await device.connect(license: License.nonprofit, timeout: _connectTimeout, mtu: 247);
    try {
      if (generation != _generation) throw StateError('Transport stopped');
      final chunkSize = (device.mtuNow - 3).clamp(20, 244);
      final services = await device.discoverServices();
      final tx = services
          .firstWhere((s) => s.uuid == _serviceGuid,
              orElse: () => throw StateError('Mesh service not found'))
          .characteristics
          .firstWhere((c) => c.uuid == _txGuid,
              orElse: () => throw StateError('Mesh characteristic not found'));
      if (generation != _generation) throw StateError('Transport stopped');
      final link = _PeerLink(device: device, tx: tx, chunkSize: chunkSize);
      // Drop the link the instant the peer vanishes, so the next send
      // opens a fresh one instead of writing into a dead connection.
      link.watch = device.connectionState
          .where((s) => s == BluetoothConnectionState.disconnected)
          .listen((_) => _closeLink(address));
      _links[address] = link;
      _evictSurplusLinks();
      return link;
    } catch (_) {
      // Setup failed after the connect succeeded: hand the slot back.
      try {
        await device.disconnect();
      } catch (_) {}
      rethrow;
    }
  }

  Future<void> _closeLink(String address) async {
    final link = _links.remove(address);
    if (link == null) return;
    await link.watch?.cancel();
    try {
      await link.device.disconnect();
    } catch (_) {}
  }

  Future<void> _closeAllLinks() async {
    for (final address in _links.keys.toList(growable: false)) {
      await _closeLink(address);
    }
  }

  /// The least recently used link gives up its slot first.
  void _evictSurplusLinks() {
    while (_links.length > _maxLinks) {
      final oldest = _links.entries.reduce(
          (a, b) => a.value.lastUsed.isBefore(b.value.lastUsed) ? a : b);
      unawaited(_closeLink(oldest.key));
    }
  }

  // ---------------------------------------------------------------------------
  // Peripheral
  // ---------------------------------------------------------------------------

  Future<void> _startPeripheral() async {
    final userId = _userId;
    if (userId == null) return;
    try {
      final ok = await _channel.invokeMethod<bool>('start', {
        'serviceUuid': _config.bleServiceUuid,
        'txUuid': _config.bleTxCharUuid,
        'serviceData': Uint8List.fromList(_tokens.serviceData(userId)),
        'localName': _tokens.advertisedName(userId),
        'logging': MeshLogger.enabled,
      });
      if (ok != true) MeshLogger.ble('Peripheral could not start');
    } on MissingPluginException {
      MeshLogger.ble('BLE peripheral not available on this platform');
    } catch (e) {
      MeshLogger.error('BLE', 'Peripheral start failed (${e.runtimeType})');
    }
  }

  Future<void> _onAdapterState(BluetoothAdapterState state) async {
    _adapterState = state;
    _reportActivity(); // the adapter is one of isActive's inputs
    if (state == BluetoothAdapterState.off) {
      _advertising = false;
      _serving = false;
      _scanning = false;
      _readers.clear();
      await _closeAllLinks();
      MeshLogger.ble('Adapter off');
    } else if (state == BluetoothAdapterState.on) {
      final generation = _generation;
      if (_advertising && _serving && _scanning) return;
      // The stack rejects calls fired right after power-on.
      await Future<void>.delayed(_adapterSettleDelay);
      if (generation != _generation || _adapterState != BluetoothAdapterState.on) return;
      MeshLogger.ble('Adapter on: re-establishing');
      if (!(_advertising && _serving)) {
        try {
          await _channel.invokeMethod<void>('stop');
        } catch (_) {}
        await _startPeripheral();
      }
      if (_wantScan) _performScan();
    }
  }

  Future<void> _onNative(MethodCall call) async {
    final args = call.arguments;
    switch (call.method) {
      case 'onBleData':
        if (args is! Map) return;
        final device = args['deviceId'], data = args['data'];
        if (device is! String || data is! Uint8List) return;
        _onChunk(device, data);
      case 'onBleDisconnected':
        if (args is Map && args['deviceId'] is String) {
          _readers.remove(args['deviceId']);
        }
      case 'onPeripheralState':
        if (args is! Map) return;
        _advertising = args['advertising'] == true;
        _serving = args['serving'] == true;
    }
  }

  void _onChunk(String device, Uint8List chunk) {
    var reader = _readers[device];
    if (reader == null) {
      if (_readers.length >= _maxReaders) _readers.remove(_readers.keys.first);
      reader = _readers[device] = FrameReader();
    }
    for (final body in reader.add(chunk)) {
      final message = _codec.decode(body);
      if (message == null) {
        MeshLogger.ble('Rejected a frame (${body.length} B)');
      } else if (!_messages.isClosed) {
        _messages.add(message);
      }
    }
  }
}

class _Peer {
  _Peer(this.token, this.lastSeen);

  final String? token;
  final DateTime lastSeen;

  /// The delivery key: the stable token, or the address of a peer whose
  /// identity is unknown (marked `?`: it may belong to another network).
  String key(String address) => token ?? '?$address';
}

class _Backoff {
  _Backoff(this.until, this.wait);

  final DateTime until;
  final Duration wait;
}

/// A GATT link held open between messages, with everything the write path
/// would otherwise have to rediscover each time.
class _PeerLink {
  _PeerLink({required this.device, required this.tx, required this.chunkSize});

  final BluetoothDevice device;
  final BluetoothCharacteristic tx;
  final int chunkSize;

  StreamSubscription<BluetoothConnectionState>? watch;
  DateTime lastUsed = DateTime.now();
}
