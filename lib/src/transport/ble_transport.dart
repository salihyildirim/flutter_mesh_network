import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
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
///   of this network and writes frames to them in MTU-sized chunks. The
///   first write on every link is the writer's identity ([Frame.identity]).
/// - **Peripheral** (advertising + GATT server, native code behind the
///   `flutter_mesh_network/ble` channel): announces this node's network tag
///   and token and passes every chunk written to it up here, where frames
///   are reassembled per sender. Native code never parses messages.
///
/// A backgrounded iPhone advertises only in Apple's "overflow area", which
/// Android cannot see. So an iPhone keeps links open to a few peers it can
/// see ([_holdLinks]), and Android writes back over a link an iPhone opened
/// to it (a GATT client on the same connection) — the only way a message
/// reaches a locked iPhone from Android.
class BleTransport implements MeshTransport {
  /// [apple] and [clock] are for tests: iOS behaviour on any host, and time
  /// that can be moved (peer freshness, back-off, idle links).
  BleTransport(this._config, this._codec, this._tokens, {bool? apple, DateTime Function()? clock})
      : _serviceGuid = Guid(_config.bleServiceUuid),
        _txGuid = Guid(_config.bleTxCharUuid),
        _apple = apple ?? (!kIsWeb && (Platform.isIOS || Platform.isMacOS)),
        _now = clock ?? DateTime.now;

  final DateTime Function() _now;

  static const _channel = MethodChannel('flutter_mesh_network/ble');

  static const _adapterSettleDelay = Duration(seconds: 1);
  static const _connectTimeout = Duration(seconds: 5);

  /// Outgoing links kept open at once. Android's controller manages about
  /// seven connections in all, and other phones' links to us count too.
  static const _maxLinks = 4;

  /// iOS: links held open to peers even with nothing to send (see class doc).
  static const _holdLinks = 2;

  /// A link nothing was written to for this long is closed (held ones stay).
  static const _linkIdle = Duration(seconds: 90);

  /// Sightings of one address closer than this are not reported again.
  static const _sightingGap = Duration(seconds: 2);

  /// The same while tracking: a searcher's steps must show up quickly.
  static const _trackingGap = Duration(milliseconds: 500);

  /// While tracking, the RSSI of linked peers is read this often.
  static const _rssiEvery = Duration(seconds: 1);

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

  /// A scan kept open reports each phone once; it is restarted this often so
  /// phones still in range are seen again (and gone ones go stale).
  static const _keepOpenRestart = Duration(minutes: 1);

  /// Advertising that failed is tried again after this, doubling up to [_maxRetry].
  static const _firstRetry = Duration(seconds: 15);
  static const _maxRetry = Duration(minutes: 5);

  static const _maxPeers = 256;
  static const _maxReaders = 64;

  final MeshConfig _config;
  final MeshCodec _codec;
  final PeerTokens _tokens;
  final Guid _serviceGuid;
  final Guid _txGuid;

  /// iOS/macOS behaviour: continuous scanning (its timers stop while the app
  /// is suspended), no scan pause around connects, links held open.
  final bool _apple;

  final _messages = StreamController<MeshMessage>.broadcast();
  final _sightings = StreamController<PeerSighting>.broadcast();
  final _devices = StreamController<DeviceSighting>.broadcast();
  final _random = Random();

  /// Peers seen advertising, by BLE address (addresses rotate; tokens do not).
  final _peers = <String, _Peer>{};

  /// Receive time of the newest scan result per address: flutter_blue_plus
  /// re-emits its whole result list on every advertisement.
  final _resultAt = <String, DateTime>{};

  /// Addresses that failed a write, with the moment they may be tried again.
  final _backoff = <String, _Backoff>{};

  /// Open GATT links by address, kept between messages.
  final _links = <String, _PeerLink>{};

  /// Addresses with a link being opened (Android reports our own outgoing
  /// connections to the GATT server too; they are not incoming ones).
  final _opening = <String>{};

  /// iOS: addresses a held link is being opened to.
  final _holding = <String>{};

  /// Android: centrals connected to our GATT server (an iPhone that holds a
  /// link to us), with the token their identity announced.
  final _inbound = <String, _Inbound>{};

  /// Frame reassembly per writing central.
  final _readers = <String, FrameReader>{};

  final _radio = RadioQueue();

  /// Bumped by [stop]: work started before it stops at its next await.
  int _generation = 0;

  bool _deviceScan = false;
  bool _tracking = false;
  bool _urgentDiscovery = false;
  Timer? _scanTimer;
  Timer? _scanRestart;
  Timer? _rssiTimer;
  int _rssiReads = 0;
  Timer? _peripheralRetry;
  Duration _retryWait = _firstRetry;
  DateTime? _lastScanStart;

  /// Wall-clock start of the current scan subscription (results are stamped
  /// by the wall clock on arrival).
  DateTime? _scanSince;
  StreamSubscription<List<ScanResult>>? _scanSubscription;
  StreamSubscription<BluetoothAdapterState>? _adapterSub;
  BluetoothAdapterState _adapterState = BluetoothAdapterState.unknown;

  /// Discovery is wanted ([start] was called) vs. a scan actually running.
  bool _wantScan = false;
  bool _wantPeripheral = false;
  bool _advertiseUnsupported = false;
  int _radioBusy = 0;
  String? _userId;

  // [isActive] and [status] inputs report every change.
  bool _scanningNow = false;
  bool get _scanning => _scanningNow;
  set _scanning(bool value) {
    _scanningNow = value;
    _reportActivity();
  }

  bool _advertising = false;
  bool _serving = false;
  bool _locationOff = false;
  bool _advertiseFailed = false;

  final _activity = StreamController<bool>.broadcast();
  final _statusChanges = StreamController<BleStatus>.broadcast();
  bool _wasActive = false;
  BleStatus? _lastStatus;

  void _reportActivity() {
    final active = isActive;
    if (active != _wasActive && !_activity.isClosed) {
      _wasActive = active;
      _activity.add(active);
    }
    final s = status;
    if (s != _lastStatus && !_statusChanges.isClosed) {
      _lastStatus = s;
      _statusChanges.add(s);
    }
  }

  bool get _adapterOn => FlutterBluePlus.adapterStateNow == BluetoothAdapterState.on;

  // ---------------------------------------------------------------------------
  // MeshTransport
  // ---------------------------------------------------------------------------

  @override
  TransportType get type => TransportType.ble;

  /// Up only while a scan or the advertiser actually runs and the adapter
  /// is on. See [status] for which of the two.
  @override
  bool get isActive => (_scanning || _advertising) && _adapterOn;

  /// Whether others can reach this phone (advertising with the GATT service
  /// in place) and whether it can find them (scanning).
  BleStatus get status => BleStatus(
        discoverable: _advertising && _serving && _adapterOn,
        discovering: _scanning && _adapterOn,
        advertiseFailed: _advertiseFailed && _adapterOn,
        advertiseUnsupported: _advertiseUnsupported,
        locationOff: _locationOff,
      );

  /// Emits [status] each time it changes.
  Stream<BleStatus> get statusChanges => _statusChanges.stream;

  /// A failed advertiser is scheduled to be started again.
  @visibleForTesting
  bool get peripheralRetryPending => _peripheralRetry != null;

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
    _wantPeripheral = true;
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
    final now = _now();
    final route = {for (final id in message.visitedNodes) _tokens.of(id)};
    // One address per phone: a phone may be known by its advertisement, by
    // a link we hold and (Android) by a link it holds to us. An open link
    // is presence in itself — a locked iPhone is never seen advertising.
    final byKey = <String, String>{};
    // A critical message (an evacuation alarm) is not held back by a peer's
    // back-off — routine traffic may have earned it at the edge of range, and
    // the phone may be reachable again; those peers are tried last.
    final critical = message.priority == MessagePriority.critical;
    final late = <String>{};
    void offer(String address, String? token) {
      if (token != null && route.contains(token)) return;
      final key = token ?? '?$address';
      if (delivered.contains(key)) return;
      if (_backedOff(address, now)) {
        if (!critical) return;
        late.add(key);
      }
      final had = byKey[key];
      if (had == null || (!_links.containsKey(had) && _links.containsKey(address))) {
        byKey[key] = address;
      }
    }

    for (final e in _links.entries) {
      offer(e.key, e.value.token ?? _peers[e.key]?.token);
    }
    for (final e in _inbound.entries) {
      offer(e.key, e.value.token);
    }
    for (final e in _peers.entries) {
      if (now.difference(e.value.lastSeen) < _peerTimeout) offer(e.key, e.value.token);
    }
    final targets = byKey.entries.toList()
      ..shuffle(_random) // relays reach different peers first
      ..sort((a, b) => (late.contains(a.key) ? 1 : 0) - (late.contains(b.key) ? 1 : 0));
    if (targets.isEmpty) return const {};

    final frame = _codec.encode(message, now: now);
    final generation = _generation;
    final priority = message.priority.index;
    return _radio.run(priority, () => _withScanPaused(() async {
          final accepted = <String>{};
          var tried = 0;
          for (final t in targets) {
            if (generation != _generation) break;
            // An alarm queued meanwhile does not wait for this job to walk all
            // its targets: the rest get this message at the next flush (it
            // stays queued until every peer has it). One target per job at
            // least, so routine traffic still moves under a stream of alarms.
            if (tried > 0 && _radio.hasWaitingAbove(priority)) break;
            tried++;
            if (await _sendFrame(t.value, frame, generation)) accepted.add(t.key);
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
    if (_wantScan && !_apple) _performScan(); // iOS scans without pause anyway
  }

  /// Toggles sweep mode: every advertisement — mesh or not — is reported
  /// on [devices], with continuous RSSI updates.
  void setDeviceScan(bool enabled) {
    if (_deviceScan == enabled) return;
    _deviceScan = enabled;
    if (_wantScan) _performScan();
  }

  /// Toggles peer tracking: discovery of this network's peers runs without
  /// pause and reports every advertisement, so RSSI follows a searcher's
  /// steps instead of arriving once per scan window; linked peers (a locked
  /// iPhone is seen only through its link) have their RSSI read every
  /// second. Keeps the service filter: a backgrounded iPhone advertises only
  /// in Apple's "overflow area", which another iPhone reports only to a scan
  /// for that service (and Android never).
  void setTracking(bool enabled) {
    if (_tracking == enabled) return;
    _tracking = enabled;
    _rssiTimer?.cancel();
    _rssiTimer = enabled ? Timer.periodic(_rssiEvery, (_) => unawaited(_readLinkRssi())) : null;
    if (_wantScan) _performScan();
  }

  @override
  Future<void> stop() async {
    _generation++;
    _wantScan = false;
    _wantPeripheral = false;
    _scanning = false;
    _scanTimer?.cancel();
    _scanTimer = null;
    _scanRestart?.cancel();
    _scanRestart = null;
    _rssiTimer?.cancel();
    _rssiTimer = null;
    _tracking = false;
    _peripheralRetry?.cancel();
    _peripheralRetry = null;
    _retryWait = _firstRetry;
    await _scanSubscription?.cancel();
    _scanSubscription = null;
    await _adapterSub?.cancel();
    _adapterSub = null;
    _adapterState = BluetoothAdapterState.unknown;
    _advertising = false;
    _serving = false;
    _locationOff = false;
    _advertiseFailed = false;
    _advertiseUnsupported = false;
    _urgentDiscovery = false;
    _peers.clear();
    _resultAt.clear();
    _backoff.clear();
    _readers.clear();
    _inbound.clear();
    _holding.clear();
    _reportActivity();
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
    await _statusChanges.close();
  }

  // ---------------------------------------------------------------------------
  // Central — scanning
  // ---------------------------------------------------------------------------

  Future<void> _startScanning() async {
    if (_wantScan) return;
    _wantScan = true;
    await _scanNow();
    _scanTimer = Timer.periodic(_config.bleRescanInterval, (_) => _onTick());
  }

  bool get _keepScanOpen => _deviceScan || _tracking || _urgentDiscovery;

  /// Housekeeping every scan interval (Dart timers do not run while an iOS
  /// app is suspended, so nothing here may be needed for iOS to keep working).
  void _onTick() {
    final now = _now();
    _closeIdleLinks(now);
    _reportLinks();
    _maybeHold();
    if (_apple) {
      // One continuous scan, which iOS duty-cycles in the background on its
      // own. iOS reports each phone once per scan, so while the app is awake
      // (this timer runs only then) the scan is renewed now and then: phones
      // still in range are seen again and stay delivery targets. A scan that
      // failed or stopped is started again.
      final last = _lastScanStart;
      if (!_scanning ||
          !FlutterBluePlus.isScanningNow ||
          last == null ||
          now.difference(last) >= _keepOpenRestart) {
        _performScan();
      }
      return;
    }
    if (_scanning && _keepScanOpen && FlutterBluePlus.isScanningNow) {
      final last = _lastScanStart;
      if (last != null && now.difference(last) < _keepOpenRestart) return;
    }
    _performScan();
  }

  /// Starts (or restarts) a scan, on Android no sooner than [_minScanGap]
  /// after the previous start; several requests in that gap become one.
  void _performScan() {
    if (!_wantScan) return;
    _scanRestart?.cancel();
    final last = _lastScanStart;
    final gap = _apple ? Duration.zero : _minScanGap;
    final wait = last == null ? Duration.zero : gap - _now().difference(last);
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
    _lastScanStart = _now();
    try {
      await FlutterBluePlus.stopScan();
      await _scanSubscription?.cancel();
      if (generation != _generation) return false;
      // The result list replays the previous scan's results on listen: they
      // are old news (flutter_blue_plus stamps results on arrival, by the
      // wall clock).
      _scanSince = DateTime.now();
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
      // A radio job may have started while the old scan was stopping: a
      // scan running under its connect would make that connect crawl.
      if (!_wantScan || _radioBusy > 0) return _scanning;
      // Discovery normally uses cheap windows (Android). Sweeps, tracking
      // and undelivered traffic keep the radio open: a peer must be caught
      // the moment it appears, not at the next window. iOS always scans
      // without a timeout: the timer that would start the next window does
      // not run while the app is suspended.
      await FlutterBluePlus.startScan(
        // A service filter keeps Android scanning with the screen off and
        // is the only way iOS reports a backgrounded iPhone; sweeps need
        // everything.
        withServices: _deviceScan ? const [] : [_serviceGuid],
        timeout: _apple || _keepScanOpen ? null : _config.bleScanDuration,
        continuousUpdates: _deviceScan || _tracking,
      );
      if (generation != _generation) {
        await FlutterBluePlus.stopScan();
        return false;
      }
      _locationOff = false;
      _scanning = true;
      if (_radioBusy > 0 && !_apple) {
        await FlutterBluePlus.stopScan(); // the job re-arms discovery when it ends
      }
    } catch (e) {
      // Android 11 and below scan only with Location turned on.
      _locationOff = '$e'.contains('Location services');
      _scanning = false;
      MeshLogger.error('BLE', 'Scan start failed (${e.runtimeType})');
    }
    _reportActivity();
    return _scanning;
  }

  void _onScanResult(ScanResult result) {
    final address = result.device.remoteId.str;
    final at = result.timeStamp;
    final now = _now();
    // flutter_blue_plus re-emits every result of the scan on each new
    // advertisement (and the previous scan's on listen). Only a newer
    // advertisement says the phone is still there; re-reading an old one
    // would keep a phone that left "present".
    final since = _scanSince;
    if (since != null && at.isBefore(since)) return;
    final last = _resultAt[address];
    if (last != null && !at.isAfter(last)) return;
    if (_resultAt.length >= 1024) {
      final cutoff = DateTime.now().subtract(_peerTimeout);
      _resultAt.removeWhere((_, t) => t.isBefore(cutoff));
    }
    _resultAt[address] = at;

    final adv = result.advertisementData;
    final hasService = adv.serviceUuids.contains(_serviceGuid);
    final serviceData = adv.serviceData[_serviceGuid];
    final isPeer = hasService || serviceData != null;
    if (_deviceScan && !_devices.isClosed) {
      _devices.add(DeviceSighting(
        id: address,
        name: adv.advName,
        rssi: result.rssi,
        isMeshPeer: isPeer,
        timestamp: at,
      ));
    }
    if (!isPeer) return;
    final parsed = PeerTokens.parse(name: adv.advName, serviceData: serviceData, hasService: hasService);
    // Another network on the same UUID (another team, another app) is not
    // a peer: writing to it would only feed a black hole.
    if (parsed != null && parsed.net != _tokens.netTag) return;
    final token = parsed?.token;
    if (token != null && token == _tokens.of(_userId ?? '')) return;

    final known = _peers[address];
    if (known != null &&
        known.token == (token ?? known.token) &&
        now.difference(known.lastSeen) < (_tracking ? _trackingGap : _sightingGap)) {
      return;
    }
    if (token != null) {
      // The same phone under a fresh (rotated) address: forget the old one.
      _peers.removeWhere((a, p) => a != address && p.token == token);
    }
    _peers[address] =
        _Peer(token ?? known?.token, now, android: serviceData != null || (known?.android ?? false));
    if (_peers.length > _maxPeers) _prunePeers(_now());
    if (!_sightings.isClosed) {
      _sightings.add(PeerSighting(
        transport: TransportType.ble,
        token: token ?? known?.token,
        rssi: result.rssi,
      ));
    }
    _maybeHold();
  }

  void _prunePeers(DateTime now) {
    _peers.removeWhere((_, p) => now.difference(p.lastSeen) >= _peerTimeout);
    _backoff.removeWhere((_, b) => !b.until.isAfter(now));
    while (_peers.length > _maxPeers) {
      _peers.remove(_peers.keys.first);
    }
  }

  // ---------------------------------------------------------------------------
  // Central — links
  // ---------------------------------------------------------------------------

  /// Android cannot scan and connect well at once: connects made during an
  /// active scan crawl or time out. Radio work runs with discovery paused,
  /// and discovery resumes once no radio work is left. iOS has no such
  /// problem, and a scan stopped there may never be restarted: the app can
  /// be suspended before the timer that would restart it fires.
  Future<T> _withScanPaused<T>(Future<T> Function() action) async {
    if (_apple) return action();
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

  void _backOff(String address) {
    final previous = _backoff[address];
    final wait = previous == null
        ? _firstBackoff
        : Duration(milliseconds: min(previous.wait.inMilliseconds * 2, _maxBackoff.inMilliseconds));
    _backoff[address] = _Backoff(_now().add(wait), wait);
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
      _backOff(address);
    }
    return ok;
  }

  Future<bool> _write(String address, Uint8List frame, int generation) async {
    if (generation != _generation) return false;
    try {
      final link = _links[address] ?? await _openLink(address, generation);
      link.lastUsed = _now();
      // Read at every frame: iOS reports the negotiated MTU only some time
      // after the connection is up, so the value at connect time is 23.
      final size = (link.device.mtuNow - 3).clamp(20, 244);
      for (var i = 0; i < frame.length; i += size) {
        if (generation != _generation) return false;
        final end = min(i + size, frame.length);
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
  /// seconds, which an SOS or a siren-stop cannot afford. [held] links stay
  /// open while idle (iOS, see the class doc).
  Future<_PeerLink> _openLink(String address, int generation, {bool held = false}) async {
    final userId = _userId;
    if (userId == null) throw StateError('Transport not started');
    await _makeRoom();
    final device = BluetoothDevice.fromId(address);
    _opening.add(address);
    try {
      try {
        // flutter_blue_plus negotiates the MTU right after connecting
        // (Android); iOS reports the negotiated value itself.
        await device.connect(license: License.nonprofit, timeout: _connectTimeout, mtu: 247);
      } catch (_) {
        // A failed MTU request (Android) can leave the link up: no orphans.
        await _disconnect(device);
        rethrow;
      }
      try {
        if (generation != _generation) throw StateError('Transport stopped');
        // No Service Changed subscription: an iPhone may refuse that CCCD
        // write or answer it with a pairing request; a stale handle simply
        // fails the next write, and the link is rebuilt.
        final services = await device.discoverServices(subscribeToServicesChanged: false);
        final tx = services
            .firstWhere((s) => s.uuid == _serviceGuid,
                orElse: () => throw StateError('Mesh service not found'))
            .characteristics
            .firstWhere((c) => c.uuid == _txGuid,
                orElse: () => throw StateError('Mesh characteristic not found'));
        if (generation != _generation) throw StateError('Transport stopped');
        // Identity first: who is writing, and "start over" for a receiver
        // that never learnt that a previous link died mid-frame.
        await tx.write(Frame.identity(_tokens.identity(userId)), withoutResponse: false);
        final link = _PeerLink(
          device: device,
          tx: tx,
          lastUsed: _now(),
          token: _peers[address]?.token ?? _inbound[address]?.token,
          held: held,
        );
        // Drop the link the instant the peer vanishes, so the next send
        // opens a fresh one instead of writing into a dead connection.
        link.watch = device.connectionState
            .where((s) => s == BluetoothConnectionState.disconnected)
            .listen((_) => unawaited(_onLinkLost(address)));
        _links[address] = link;
        return link;
      } catch (_) {
        // Setup failed after the connect succeeded: hand the slot back.
        await _disconnect(device);
        rethrow;
      }
    } finally {
      _opening.remove(address);
    }
  }

  static Future<void> _disconnect(BluetoothDevice device) async {
    try {
      await device.disconnect();
    } catch (_) {}
  }

  /// Makes room for one more link: the least recently used goes first,
  /// held links last.
  Future<void> _makeRoom() async {
    while (_links.length >= _maxLinks) {
      final idle = _links.entries.where((e) => !e.value.held).toList();
      final pool = idle.isEmpty ? _links.entries.toList() : idle;
      final oldest = pool.reduce((a, b) => a.value.lastUsed.isBefore(b.value.lastUsed) ? a : b);
      await _closeLink(oldest.key);
    }
  }

  Future<void> _onLinkLost(String address) async {
    final held = _links[address]?.held ?? false;
    await _closeLink(address);
    // iOS reports a peer once per scan: restart it so the peer, once back
    // in range, is reported again and the held link re-established.
    if (held && _wantScan) {
      _performScan();
      _maybeHold(); // another peer in range can take the slot meanwhile
    }
  }

  Future<void> _closeLink(String address) async {
    final link = _links.remove(address);
    if (link == null) return;
    await link.watch?.cancel();
    await _disconnect(link.device);
  }

  Future<void> _closeAllLinks() async {
    for (final address in _links.keys.toList(growable: false)) {
      await _closeLink(address);
    }
  }

  void _closeIdleLinks(DateTime now) {
    if (_tracking) return; // their RSSI is what the searcher follows
    for (final e in _links.entries.toList(growable: false)) {
      if (!e.value.held && now.difference(e.value.lastUsed) > _linkIdle) {
        unawaited(_closeLink(e.key));
      }
    }
  }

  /// iOS: keeps up to [_holdLinks] links open, preferring Android peers
  /// (other iPhones see this one even when it is locked; Android peers can
  /// reach it only over a link it holds), then the most recently seen.
  /// Re-evaluated whenever a slot frees up: in the background iOS reports a
  /// peer once per scan, so a peer passed over now may not be reported again.
  void _maybeHold() {
    if (!_apple || !_wantScan) return;
    final free = _holdLinks - _links.values.where((l) => l.held).length - _holding.length;
    if (free <= 0) return;
    final now = _now();
    final candidates = _peers.entries
        .where((e) =>
            now.difference(e.value.lastSeen) < _peerTimeout &&
            !_links.containsKey(e.key) &&
            !_holding.contains(e.key) &&
            !_backedOff(e.key, now))
        .toList()
      ..sort((a, b) => a.value.android != b.value.android
          ? (a.value.android ? -1 : 1)
          : b.value.lastSeen.compareTo(a.value.lastSeen));
    for (final e in candidates.take(free)) {
      _hold(e.key);
    }
  }

  void _hold(String address) {
    _holding.add(address);
    final generation = _generation;
    unawaited(_radio.run(MessagePriority.low.index, () async {
      var failed = false;
      try {
        if (generation != _generation || _links.containsKey(address)) return;
        await _openLink(address, generation, held: true);
      } catch (e) {
        MeshLogger.error('BLE', 'Could not hold a link (${e.runtimeType})');
        _backOff(address);
        failed = true;
      } finally {
        _holding.remove(address);
      }
      if (failed && generation == _generation) _maybeHold(); // the slot is free again
    }));
  }

  /// A link is radio contact: linked peers are reported as present (a
  /// locked iPhone is seen no other way).
  void _reportLinks() {
    if (_sightings.isClosed) return;
    final tokens = {
      for (final l in _links.values)
        if (l.token != null) l.token!,
      for (final i in _inbound.values)
        if (i.token != null) i.token!,
    };
    for (final t in tokens) {
      _sightings.add(PeerSighting(transport: TransportType.ble, token: t));
    }
  }

  /// Tracking: the RSSI of every linked peer, and (Android) a reverse link
  /// to an identified iPhone that holds one to us, so it can be measured too.
  Future<void> _readLinkRssi() async {
    if (!_tracking || !_wantScan || _rssiReads > 0) return; // last round still running
    final generation = _generation;
    for (final e in _links.entries.toList(growable: false)) {
      final token = e.value.token;
      if (token == null) continue;
      // One radio job per read: an alarm waits for at most one of them.
      _rssiReads++;
      unawaited(_radio.run(MessagePriority.low.index, () async {
        try {
          if (generation != _generation || !_tracking || _links[e.key] != e.value) return;
          final rssi = await e.value.device.readRssi(timeout: 2);
          if (_tracking && !_sightings.isClosed) {
            _sightings.add(PeerSighting(transport: TransportType.ble, token: token, rssi: rssi));
          }
        } catch (_) {
          // The link is checked by the next write or its disconnect event.
        } finally {
          _rssiReads--;
        }
      }));
    }
    final now = _now();
    for (final e in _inbound.entries.toList(growable: false)) {
      if (e.value.token == null ||
          _links.containsKey(e.key) ||
          _opening.contains(e.key) ||
          _backedOff(e.key, now)) {
        continue;
      }
      final generation = _generation;
      unawaited(_radio.run(MessagePriority.low.index, () async {
        try {
          if (generation == _generation && _tracking && !_links.containsKey(e.key)) {
            // A connect under a running scan crawls on Android.
            await _withScanPaused(() => _openLink(e.key, generation));
          }
        } catch (_) {
          _backOff(e.key);
        }
      }));
      break; // one at a time: the next tick picks the next
    }
  }

  // ---------------------------------------------------------------------------
  // Peripheral
  // ---------------------------------------------------------------------------

  Future<void> _startPeripheral() async {
    final userId = _userId;
    if (userId == null || !_wantPeripheral || _advertiseUnsupported) return;
    try {
      final ok = await _channel.invokeMethod<bool>('start', {
        'serviceUuid': _config.bleServiceUuid,
        'txUuid': _config.bleTxCharUuid,
        'serviceData': Uint8List.fromList(_tokens.serviceData(userId)),
        'localName': _tokens.advertisedName(userId),
        'logging': MeshLogger.enabled,
      });
      if (ok != true) {
        MeshLogger.ble('Peripheral could not start');
        _peripheralFailed();
      }
    } on MissingPluginException {
      MeshLogger.ble('BLE peripheral not available on this platform');
    } catch (e) {
      MeshLogger.error('BLE', 'Peripheral start failed (${e.runtimeType})');
      _peripheralFailed();
    }
  }

  void _peripheralFailed() {
    _advertiseFailed = true;
    _reportActivity();
    _retryPeripheral();
  }

  /// Advertising failed (another app holds the advertisers, an internal
  /// error, the service could not be added): try again, less and less often.
  void _retryPeripheral() {
    if (!_wantPeripheral || _advertiseUnsupported || _peripheralRetry != null) return;
    final wait = _retryWait;
    _retryWait = Duration(milliseconds: min(wait.inMilliseconds * 2, _maxRetry.inMilliseconds));
    _peripheralRetry = Timer(wait, () {
      _peripheralRetry = null;
      if (_wantPeripheral && _adapterOn && !(_advertising && _serving)) unawaited(_startPeripheral());
    });
  }

  Future<void> _onAdapterState(BluetoothAdapterState state) async {
    _adapterState = state;
    _reportActivity(); // the adapter is one of isActive's inputs
    if (state == BluetoothAdapterState.off) {
      _advertising = false;
      _serving = false;
      _scanning = false;
      _readers.clear();
      _inbound.clear();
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
        _peripheralRetry?.cancel();
        _peripheralRetry = null;
        _retryWait = _firstRetry;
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
      case 'onBleConnected':
        // Android: a central connected to our GATT server. Our own outgoing
        // links are reported here too; they are not incoming ones.
        if (args is! Map) return;
        final id = args['deviceId'];
        if (id is! String || _links.containsKey(id) || _opening.contains(id) || _inbound.containsKey(id)) {
          return;
        }
        _inbound[id] = _Inbound();
        // Android drops a connection no local app holds: hold it for the
        // central (an iPhone keeps this link open to be reachable).
        unawaited(_channel
            .invokeMethod<void>('holdInbound', {'deviceId': id})
            .catchError((Object e) => MeshLogger.error('BLE', 'Could not hold an incoming link (${e.runtimeType})')));
        // A phone that connects to us is in range: what waits for it can go.
        if (!_sightings.isClosed) _sightings.add(const PeerSighting(transport: TransportType.ble));
      case 'onBleDisconnected':
        if (args is Map && args['deviceId'] is String) {
          final id = args['deviceId'] as String;
          _readers.remove(id);
          _inbound.remove(id);
        }
      case 'onPeripheralState':
        if (args is! Map) return;
        _advertising = args['advertising'] == true;
        _serving = args['serving'] == true;
        final error = args['error'];
        // 1: data too large, 5: feature unsupported — retrying cannot help.
        if (error == 1 || error == 5) _advertiseUnsupported = true;
        if (_advertising && _serving) {
          _advertiseFailed = false;
          _peripheralRetry?.cancel();
          _peripheralRetry = null;
          _retryWait = _firstRetry;
          _reportActivity();
        } else if (error != null) {
          _peripheralFailed();
        } else {
          _reportActivity();
        }
    }
  }

  void _onChunk(String device, Uint8List chunk) {
    final identity = Frame.identityOf(chunk);
    if (identity != null) {
      // A new link from this central: whatever half-frame is left from the
      // previous one will never be completed.
      _readers[device]?.reset();
      final parsed = PeerTokens.fromIdentity(identity);
      if (parsed == null || parsed.net != _tokens.netTag) return;
      _inbound[device]?.token = parsed.token;
      final link = _links[device];
      if (link != null) link.token ??= parsed.token;
      if (!_sightings.isClosed) {
        _sightings.add(PeerSighting(transport: TransportType.ble, token: parsed.token));
      }
      return;
    }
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

/// Which way BLE works on this phone right now.
class BleStatus {
  const BleStatus({
    required this.discoverable,
    required this.discovering,
    this.advertiseFailed = false,
    this.advertiseUnsupported = false,
    this.locationOff = false,
  });

  /// Others can find and reach this phone (advertising, GATT service up).
  /// False for a moment after start, until the radio confirms it.
  final bool discoverable;

  /// This phone can find others (scanning).
  final bool discovering;

  /// Advertising (or the GATT service) failed and is being retried — as
  /// opposed to [discoverable] still being false while it starts.
  final bool advertiseFailed;

  /// This phone cannot advertise at all (no peripheral support, or the
  /// advertisement does not fit): nobody can reach it; retrying cannot help.
  final bool advertiseUnsupported;

  /// Scanning failed because Location is off (Android 11 and below scan
  /// only with Location on).
  final bool locationOff;

  @override
  bool operator ==(Object other) =>
      other is BleStatus &&
      other.discoverable == discoverable &&
      other.discovering == discovering &&
      other.advertiseFailed == advertiseFailed &&
      other.advertiseUnsupported == advertiseUnsupported &&
      other.locationOff == locationOff;

  @override
  int get hashCode => Object.hash(discoverable, discovering, advertiseFailed, advertiseUnsupported, locationOff);

  @override
  String toString() => 'BleStatus(discoverable: $discoverable, discovering: $discovering, '
      'advertiseFailed: $advertiseFailed, advertiseUnsupported: $advertiseUnsupported, locationOff: $locationOff)';
}

class _Peer {
  _Peer(this.token, this.lastSeen, {this.android = false});

  final String? token;
  final DateTime lastSeen;

  /// Advertised its token in service data: an Android phone.
  final bool android;
}

/// Android: a central linked to our GATT server.
class _Inbound {
  String? token;
}

class _Backoff {
  _Backoff(this.until, this.wait);

  final DateTime until;
  final Duration wait;
}

/// A GATT link held open between messages, with everything the write path
/// would otherwise have to rediscover each time.
class _PeerLink {
  _PeerLink({
    required this.device,
    required this.tx,
    required this.lastUsed,
    this.token,
    this.held = false,
  });

  final BluetoothDevice device;
  final BluetoothCharacteristic tx;
  String? token;
  final bool held;
  DateTime lastUsed;

  StreamSubscription<BluetoothConnectionState>? watch;
}
