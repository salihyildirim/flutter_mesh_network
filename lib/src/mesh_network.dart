import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

import 'config.dart';
import 'logger.dart';
import 'models/device_sighting.dart';
import 'models/enums.dart';
import 'models/mesh_message.dart';
import 'models/mesh_node.dart';
import 'protocol/codec.dart';
import 'protocol/peer_token.dart';
import 'routing/mesh_router.dart';
import 'storage/mesh_storage.dart';
import 'storage/mesh_store.dart';
import 'transport/ble_transport.dart';
import 'transport/nearby_transport.dart';
import 'transport/transport.dart';

/// The entry point of the library: an offline mesh network between nearby
/// devices, with no internet or cellular infrastructure.
///
/// ```dart
/// final mesh = MeshNetwork(config: MeshConfig(networkKey: teamKey));
/// mesh.onMessage.listen((m) => print('${m.senderName}: ${m.payload}'));
/// if (await MeshNetwork.requestPermissions()) {
///   await mesh.start(userId: myStableId, userName: 'Ada');
///   await mesh.sendText('At the north entrance');
/// }
/// await mesh.dispose();
/// ```
///
/// Create it once and keep it for the life of the app (a service or
/// singleton, never a widget's `build`): only one instance may exist per
/// isolate, because the native radios are shared. Dispose the old one before
/// creating another.
class MeshNetwork {
  /// Creates a mesh network with the given [config]. Nothing touches the
  /// radio until [start].
  ///
  /// Throws [ArgumentError] for a configuration that cannot work — a network
  /// key that is not 32 bytes, a BLE UUID that is not a full 128-bit UUID,
  /// a lifetime or interval that is not positive, an invalid
  /// [MeshConfig.serviceName] with the nearby transport — and [StateError]
  /// when another, undisposed instance exists.
  factory MeshNetwork({MeshConfig config = const MeshConfig()}) {
    if (_live != null) {
      throw StateError(
          'Only one MeshNetwork may exist at a time; dispose the other first');
    }
    MeshLogger.enabled = config.enableLogging;
    final codec = MeshCodec(config);
    final tokens = PeerTokens(config.networkKey);
    final mesh = MeshNetwork._(
      config,
      [
        if (config.transports.contains(TransportType.ble))
          BleTransport(config, codec, tokens),
        if (config.transports.contains(TransportType.nearby))
          NearbyTransport(config, codec),
      ],
      config.persistData
          ? SqliteMeshStore(config.databaseName)
          : MemoryMeshStore(),
      tokens,
      codec.isSealed,
    );
    _live = mesh;
    return mesh;
  }

  /// Builds a network on your own transports and storage: another radio (a
  /// LAN, LoRa, a simulated medium) or a whole mesh inside a unit test.
  ///
  /// Not subject to the one-instance rule, and no platform setup is checked.
  /// [store] defaults to memory. [clock] stands in for this device's clock
  /// (messages are dated with it), e.g. to simulate devices whose clocks
  /// disagree; the transports must decode with the same clock.
  factory MeshNetwork.custom({
    required MeshConfig config,
    required List<MeshTransport> transports,
    MeshStore? store,
    DateTime Function()? clock,
  }) =>
      MeshNetwork._(config, transports, store ?? MemoryMeshStore(),
          PeerTokens(config.networkKey), MeshCodec(config).isSealed,
          clock: clock);

  MeshNetwork._(
      this.config, this._transports, this._store, this._tokens, this.isSealed,
      {DateTime Function()? clock})
      : _router = MeshRouter(
            config: _checked(config),
            transports: _transports,
            store: _store,
            tokens: _tokens,
            clock: clock);

  /// Settings no phone could work with fail here, in release builds too:
  /// the asserts of [MeshConfig] run in debug builds only, and a const
  /// constructor cannot compare durations.
  static MeshConfig _checked(MeshConfig config) {
    for (final (name, value) in [
      ('messageTtl', config.messageTtl),
      ('sosTtl', config.sosTtl),
      ('commandTtl', config.commandTtl),
      ('bleScanDuration', config.bleScanDuration),
      ('bleRescanInterval', config.bleRescanInterval),
      ('staleNodeThreshold', config.staleNodeThreshold),
    ]) {
      if (value <= Duration.zero) {
        throw ArgumentError.value('$value', name, 'Must be positive');
      }
    }
    if (config.maxClockSkew.isNegative) {
      throw ArgumentError.value(
          '${config.maxClockSkew}', 'maxClockSkew', 'Must not be negative');
    }
    RangeError.checkValueInInterval(config.maxHops, 1, 32, 'maxHops');
    RangeError.checkValueInInterval(
        config.maxPayloadBytes, 1, 48 * 1024, 'maxPayloadBytes');
    return config;
  }

  static MeshNetwork? _live;

  /// The teardown of the instance disposed last while it runs, and the zone
  /// it runs in: the next instance shares the native radios with it.
  static (Future<void>, Zone)? _releasing;

  /// How long [start] waits for that teardown at most.
  static const _handOver = Duration(seconds: 10);

  /// The configuration this network was created with.
  final MeshConfig config;

  /// Whether traffic is sealed with [MeshConfig.networkKey].
  final bool isSealed;

  final List<MeshTransport> _transports;
  final MeshStore _store;
  final PeerTokens _tokens;
  final MeshRouter _router;

  String? _userId;
  bool _running = false;
  bool _disposed = false;
  Future<void> _lifecycle = Future.value();

  // ---------------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------------

  /// Whether the mesh network is running.
  bool get isRunning => _running;

  /// This node's user id while running.
  String? get userId => _userId;

  /// Known nodes heard from within the last five minutes.
  int get onlineNodeCount => _router.onlineNodeCount;

  /// Peers in direct radio range right now, including ones that have not
  /// sent anything yet (and so have no name).
  int get neighborCount => _router.neighbourCount;

  /// This device's own messages that no identified peer has accepted yet;
  /// they go out as soon as one comes into range. Messages it only carries
  /// for others are not counted.
  int get pendingCount => _router.pendingCount;

  /// All known nodes, keyed by user id.
  Map<String, MeshNode> get knownNodes => _router.knownNodes;

  /// Transports that are currently up. Empty while running means nobody
  /// can be reached — typically Bluetooth is off or permission was denied.
  List<TransportType> get activeTransports =>
      [for (final t in _transports.where((t) => t.isActive)) t.type];

  /// Which way BLE works right now: others can reach this phone
  /// (`discoverable`), it can find them (`discovering`), and whether
  /// scanning is blocked by Location being off (Android 11 and below).
  /// A phone that only scans can send but not receive; one that only
  /// advertises can receive but not deliver replies. `null` without BLE.
  BleStatus? get bleStatus => _ble?.status;

  /// Emits [bleStatus] each time it changes.
  Stream<BleStatus> get onBleStatusChanged =>
      _ble?.statusChanges ?? const Stream.empty();

  /// Emits [activeTransports] each time it changes. Bluetooth coming back
  /// on is not the moment the mesh works again — advertising and discovery
  /// are re-established seconds later — so an indicator such as "listening"
  /// should follow this stream, not the adapter state. Cancelling completes
  /// at once.
  Stream<List<TransportType>> get onActiveTransportsChanged {
    final subs = <StreamSubscription<bool>>[];
    late List<TransportType> last;
    late final StreamController<List<TransportType>> out;
    void check(bool _) {
      final now = activeTransports;
      if (listEquals(now, last)) return;
      last = now;
      out.add(now);
    }

    out = StreamController<List<TransportType>>(
      onListen: () {
        last = activeTransports;
        for (final t in _transports) {
          subs.add(t.activity.listen(check));
        }
      },
      // A plain Future<void>: callers may chain it as such (e.g. a timeout).
      onCancel: () async {
        for (final s in subs) {
          unawaited(s.cancel()); // see MeshRouter.stop
        }
      },
    );
    return out.stream;
  }

  /// The active transport strategy.
  TransportStrategy get strategy => _router.strategy;

  /// Asks for the runtime permissions BLE needs and returns whether all were
  /// granted: on Android 12+ the nearby-device permissions (scan, advertise,
  /// connect), on Android 11 and below fine location (BLE scanning requires
  /// it there). With [nearby], also what Wi-Fi Aware needs (nearby Wi-Fi
  /// devices on Android 13+, fine location below). Call before [start];
  /// without them the transports do not come up.
  ///
  /// iOS asks the user by itself the first time Bluetooth is used, so this
  /// reports `true` there until the user has refused (then `false`: only
  /// the Settings app can change it; [radioState] reports
  /// [RadioState.unauthorized]).
  ///
  /// Throws [StateError] when the app's platform setup is incomplete — see
  /// [start].
  static Future<bool> requestPermissions({bool nearby = false}) async {
    final problem = await BleTransport.setupProblem();
    if (problem != null) throw StateError(problem);
    return BleTransport.requestPermissions(nearby: nearby);
  }

  /// Whether the device's Bluetooth adapter is on. Check before [start] to
  /// warn the user: BLE fails silently when the adapter is off.
  static Future<bool> isBluetoothOn() async {
    try {
      if (!await _isSupported()) return false;
      final state = await FlutterBluePlus.adapterState
          .firstWhere((s) => s != BluetoothAdapterState.unknown)
          .timeout(const Duration(seconds: 3));
      return state == BluetoothAdapterState.on;
    } catch (_) {
      return false;
    }
  }

  /// Asks the OS to turn Bluetooth on (consent dialog on Android; no-op on
  /// iOS). The outcome arrives through [bluetoothState].
  static Future<void> requestBluetoothOn() async {
    // Only Android can turn the adapter on. Elsewhere flutter_blue_plus'
    // turnOn() fails after it has started waiting for the answer, and that
    // orphaned wait later surfaces as an uncaught "Bad state: No element".
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      if (!await FlutterBluePlus.isSupported) return;
      await FlutterBluePlus.turnOn();
    } catch (e) {
      MeshLogger.error(
          'BLE', 'Bluetooth enable request failed (${e.runtimeType})');
    }
  }

  /// Bluetooth adapter on/off, emitted on every change. Where there is no
  /// Bluetooth stack at all (simulator, tests) it reports `false`.
  static Stream<bool> get bluetoothState =>
      radioState.map((s) => s == RadioState.on).distinct();

  /// The Bluetooth radio's state in more detail than [bluetoothState]:
  /// apps can tell "turn Bluetooth on" from "grant the Bluetooth
  /// permission in Settings" (iOS reports a denied permission here).
  ///
  /// Cancelling a subscription completes at once. (Built from stream
  /// operators on purpose: an `async*` generator waiting inside `await for`
  /// would not finish cancelling until the adapter state next changed —
  /// possibly never — and would hang an app that awaits the cancel.)
  static Stream<RadioState> get radioState => Stream.fromFuture(_isSupported())
      // Where there is no Bluetooth stack, flutter_blue_plus fails outside
      // the stream it returns; support is checked first so nothing escapes.
      .asyncExpand((supported) => supported
          ? FlutterBluePlus.adapterState
              .map(_radioOf)
              .where((s) => s != null)
              .cast<RadioState>()
          : Stream.value(RadioState.unavailable))
      .transform(StreamTransformer<RadioState, RadioState>.fromHandlers(
        handleError: (error, stackTrace, sink) =>
            sink.add(RadioState.unavailable),
      ))
      .distinct();

  static Future<bool> _isSupported() async {
    try {
      // Not before the platform setup is known to be complete: see
      // BleTransport.setupProblem.
      if (await BleTransport.setupProblem() != null) return false;
      return await FlutterBluePlus.isSupported;
    } catch (_) {
      return false;
    }
  }

  static RadioState? _radioOf(BluetoothAdapterState s) => switch (s) {
        BluetoothAdapterState.on => RadioState.on,
        BluetoothAdapterState.off ||
        BluetoothAdapterState.turningOff ||
        BluetoothAdapterState.turningOn =>
          RadioState.off,
        BluetoothAdapterState.unauthorized => RadioState.unauthorized,
        BluetoothAdapterState.unavailable => RadioState.unavailable,
        BluetoothAdapterState.unknown => null,
      };

  // ---------------------------------------------------------------------------
  // Streams
  // ---------------------------------------------------------------------------

  /// Messages received by this node — broadcasts and messages addressed to
  /// it — plus the messages it sends itself (compare [MeshMessage.senderId]
  /// with [userId] to tell them apart).
  Stream<MeshMessage> get onMessage => _router.messages;

  /// This device's own messages, each at the moment the first peer in range
  /// has accepted it: the message has left the phone (the single tick of a
  /// chat app). One sent with nobody in range is reported when somebody
  /// turns up, at any time until it expires.
  ///
  /// It says the message is on its way, not that it arrived: across several
  /// hops only the recipient can confirm that, by answering (see
  /// [sendCommand]). Reported once per message — and once more if the mesh
  /// is restarted while the message is alive, when it goes out anew.
  ///
  /// A stream event arrives after the code that is running: a message that
  /// was accepted during the send is reported just after `await sendText`
  /// returns. Right after a send, ask [isAccepted].
  Stream<MeshMessage> get onMessageAccepted => _router.accepted;

  /// Whether a peer has accepted the message with [messageId] — asked right
  /// after a send: whether anybody in range took it. `false` while it waits
  /// for its first peer, and for a message this device no longer carries
  /// (it expired, a newer position beacon replaced it, or the mesh was
  /// restarted since).
  bool isAccepted(String messageId) => _router.isAccepted(messageId);

  /// Emits whenever a node is discovered or updated.
  Stream<MeshNode> get onNodeChanged => _router.nodes;

  /// Raw BLE advertisements (mesh or not) between [startDeviceScan] and
  /// [stopDeviceScan], for victim-device sweeps. Identity clustering and
  /// interpretation are the app's job.
  Stream<DeviceSighting> get onDeviceSighted =>
      _ble?.devices ?? const Stream.empty();

  /// Starts emitting every BLE advertisement on [onDeviceSighted].
  void startDeviceScan() => _ble?.setDeviceScan(true);

  /// Stops [onDeviceSighted] and returns to duty-cycled discovery.
  void stopDeviceScan() => _ble?.setDeviceScan(false);

  /// Keeps discovery of this network's peers running without pause, with
  /// an RSSI update per peer about twice a second in [knownNodes]
  /// (`signalStrength`, `signalAt`) and [onNodeChanged] — e.g. to guide
  /// a searcher towards a teammate's phone. Pass that teammate as [nodeId]:
  /// a phone seen only through its BLE link (a locked iPhone) is then
  /// measured over that link, the others are left alone. Costs battery:
  /// call [stopPeerTracking] when done.
  void startPeerTracking({String? nodeId}) => _ble?.setTracking(true,
      token: nodeId == null ? null : _tokens.of(nodeId));

  /// Returns to duty-cycled discovery.
  void stopPeerTracking() => _ble?.setTracking(false);

  /// Runs [action] while the mesh leaves the Bluetooth scanner alone, for
  /// apps that use flutter_blue_plus themselves (a sensor, a LoRa radio).
  /// An app has one scanner: the mesh restarts it on its own schedule, which
  /// would end your scan, and your scan would end the mesh's.
  ///
  /// ```dart
  /// final sensor = await mesh.withBleScanPaused(() => findMySensor());
  /// ```
  ///
  /// Meanwhile this phone finds no new peers; it stays discoverable, receives,
  /// and sends to the peers it already knows. Discovery resumes when [action]
  /// completes or throws — when the last one does, if calls overlap — so keep
  /// it short. Without the Bluetooth transport, [action] simply runs.
  Future<T> withBleScanPaused<T>(Future<T> Function() action) =>
      _ble?.withScannerReleased(action) ?? action();

  BleTransport? get _ble {
    for (final t in _transports) {
      if (t is BleTransport) return t;
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  /// Starts the mesh.
  ///
  /// [userId] must be unique within the mesh and stable for as long as
  /// peers should recognise this device (a random id per app install is a
  /// good default; a new one per session hides the device from long-term
  /// tracking). [userName] travels inside messages only — sealed when a
  /// network key is set — never in Bluetooth advertisements.
  ///
  /// Throws [ArgumentError] for a [userId] that is empty or longer than
  /// [MeshMessage.maxIdLength] characters and a [userName] longer than
  /// [MeshMessage.maxNameLength]: other devices drop every message of such
  /// a sender.
  ///
  /// Completes even when no radio could be brought up (Bluetooth off, a
  /// permission denied): the mesh then runs without transports and picks
  /// Bluetooth up when it becomes available (the experimental nearby
  /// transport only at the next [start]). Check [activeTransports] or
  /// follow [onActiveTransportsChanged] to tell the user.
  ///
  /// Throws [StateError] when the app's platform setup makes a configured
  /// transport unusable, with a message that names what to add: on iOS a
  /// missing `NSBluetoothAlwaysUsageDescription` in Info.plist (iOS would
  /// terminate the app at the first Bluetooth call), on Android a permission
  /// the manifest does not declare for the device's Android version. A
  /// developer mistake, not a runtime condition: it shows on the first run.
  ///
  /// Calls are serialised with [stop]: overlapping calls cannot leave the
  /// radios half-started.
  Future<void> start({required String userId, required String userName}) {
    if (userId.isEmpty || userId.length > MeshMessage.maxIdLength) {
      throw ArgumentError.value(
          userId, 'userId', 'Must be 1–${MeshMessage.maxIdLength} characters');
    }
    if (userName.length > MeshMessage.maxNameLength) {
      throw ArgumentError.value(userName, 'userName',
          'Must be at most ${MeshMessage.maxNameLength} characters');
    }
    return _serial(() async {
      _checkNotDisposed();
      if (_running) return;
      // An instance disposed just before may still be closing the radios
      // this one is about to use: its teardown would take them down again.
      // Not one of another zone, though — what a test that has ended left
      // behind never gets any further.
      final releasing = _releasing;
      if (releasing != null && identical(releasing.$2, Zone.current)) {
        await releasing.$1.timeout(_handOver, onTimeout: () {
          MeshLogger.error(
              'Mesh', 'The previous instance is still closing its radios');
        });
      }
      for (final t in _transports) {
        final problem = switch (t) {
          BleTransport() => await BleTransport.setupProblem(),
          NearbyTransport() =>
            await NearbyTransport.setupProblem(config.serviceName),
          _ => null,
        };
        if (problem != null) throw StateError(problem);
      }
      // The router first: it has read its store and listens by the time a
      // radio takes the first message.
      await _router.start(userId, userName);
      final started = <TransportType>[];
      for (final t in _transports) {
        try {
          if (await t.start(userId: userId)) {
            started.add(t.type);
          }
        } catch (e) {
          MeshLogger.error('Mesh',
              'Transport ${t.type.name} failed to start (${e.runtimeType})');
        }
      }
      _userId = userId;
      _running = true;
      MeshLogger.mesh(started.isEmpty
          ? 'Running, but no transport is up (Bluetooth off or permission missing?)'
          : 'Running on ${started.map((t) => t.name).join(', ')}');
    });
  }

  /// Stops the mesh; [start] may be called again. Live messages stay in
  /// the store and are offered again after the next [start] (the 200 most
  /// urgent, if there are more).
  Future<void> stop() => _serial(() async {
        if (!_running) return;
        _running = false;
        // The radios first: while one is up it takes what peers write to
        // it, and the router must still be there for that.
        for (final t in _transports) {
          await t.stop().catchError((Object e) {
            MeshLogger.error('Mesh',
                'Transport ${t.type.name} failed to stop (${e.runtimeType})');
          });
        }
        await _router.stop();
        MeshLogger.mesh('Stopped');
      });

  /// Releases all resources. The instance cannot be used afterwards.
  ///
  /// Another instance may be created at once; its [start] waits, ten
  /// seconds at most, until this one has let go of the radios.
  Future<void> dispose() {
    final done = _serial(() async {
      if (_disposed) return;
      _running = false;
      _disposed = true;
      for (final t in _transports) {
        await t.dispose().catchError((Object _) {});
      }
      await _router.dispose();
      await _store.close().catchError((Object _) {});
    });
    if (identical(_live, this)) {
      _live = null;
      late final Future<void> released;
      released =
          done.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
        if (identical(_releasing?.$1, released)) _releasing = null;
      });
      _releasing = (released, Zone.current);
    }
    return done;
  }

  Future<void> _serial(Future<void> Function() action) {
    final next = _lifecycle.then((_) => action());
    _lifecycle = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  void _checkNotDisposed() {
    if (_disposed) throw StateError('MeshNetwork was disposed');
  }

  // ---------------------------------------------------------------------------
  // Messaging
  // ---------------------------------------------------------------------------

  /// Sends a text message to everyone, or to [targetId] only.
  ///
  /// Like every send method: the message is stored, reported on [onMessage]
  /// and offered to the peers in range, and the future completes after that
  /// first round — which can take seconds over Bluetooth, so do not hold the
  /// UI on it. Peers that come into range later still get the message until
  /// its lifetime ends. Throws [StateError] while the mesh is not running and
  /// [ArgumentError] for a payload over [MeshConfig.maxPayloadBytes] or a
  /// [targetId] no device can have (empty, or over
  /// [MeshMessage.maxIdLength] characters): pass `null` for everyone.
  Future<MeshMessage> sendText(String text, {String? targetId}) => _router.send(
        type: MessageType.text,
        priority: MessagePriority.normal,
        payload: text,
        ttl: config.messageTtl,
        targetId: targetId,
      );

  /// Sends an SOS and switches to the emergency strategy. Give the user's
  /// position when one is known; an SOS without one still goes out (there is
  /// rarely a GPS fix indoors or under rubble). The SOS stays on other nodes
  /// until [cancelSos].
  Future<MeshMessage> sendSos({double? latitude, double? longitude}) {
    _checkPosition(latitude, longitude);
    return _router.sendSos(latitude, longitude);
  }

  /// Tells every node this user's SOS is over and restores the strategy
  /// that was active before [sendSos].
  Future<MeshMessage> cancelSos({double? latitude, double? longitude}) {
    _checkPosition(latitude, longitude);
    return _router.cancelSos(latitude: latitude, longitude: longitude);
  }

  /// Sends an application-defined command (typically JSON) to everyone or
  /// to [targetId]. By default at high priority with [MeshConfig.commandTtl]
  /// and the configured hop limit. Radio work runs by priority, so an urgent
  /// command (e.g. an evacuation alarm, [MessagePriority.critical]) overtakes
  /// routine ones queued before it; routine chatter can use a lower
  /// priority, fewer hops ([maxHops]) and a shorter life ([ttl], at most
  /// [MeshConfig.commandTtl]).
  Future<MeshMessage> sendCommand(
    String payload, {
    String? targetId,
    MessagePriority priority = MessagePriority.high,
    int? maxHops,
    Duration? ttl,
  }) {
    if (maxHops != null && maxHops < 1) {
      throw ArgumentError.value(maxHops, 'maxHops', 'Must be at least 1');
    }
    if (ttl != null && ttl <= Duration.zero) {
      throw ArgumentError.value(ttl, 'ttl', 'Must be positive');
    }
    return _router.send(
      type: MessageType.command,
      priority: priority,
      payload: payload,
      ttl: ttl == null || ttl > config.commandTtl ? config.commandTtl : ttl,
      targetId: targetId,
      maxHops: maxHops,
    );
  }

  /// Broadcasts the user's position as a beacon (three hops). A position is
  /// news until the next one: phones keep only a user's newest beacon for
  /// those that come into range later.
  Future<MeshMessage> broadcastLocation({
    required double latitude,
    required double longitude,
  }) {
    _checkPosition(latitude, longitude);
    return _router.broadcastLocation(latitude, longitude);
  }

  /// A position is both coordinates, in range — or neither.
  static void _checkPosition(double? latitude, double? longitude) {
    if (latitude == null && longitude == null) return;
    if (latitude == null || longitude == null) {
      throw ArgumentError('Give both latitude and longitude, or neither');
    }
    if (!(latitude.abs() <= 90) || !(longitude.abs() <= 180)) {
      throw ArgumentError('Invalid coordinates: $latitude, $longitude');
    }
  }

  // ---------------------------------------------------------------------------
  // Configuration
  // ---------------------------------------------------------------------------

  /// Changes the transport strategy at runtime.
  void setStrategy(TransportStrategy strategy) => _router.setStrategy(strategy);

  /// Informs the library of the battery level (0.0 – 1.0) so it can save
  /// power when it runs low.
  void setBatteryLevel(double level) => _router.setBatteryLevel(level);

  // ---------------------------------------------------------------------------
  // History
  // ---------------------------------------------------------------------------

  /// What this user sent and received — broadcasts and the messages
  /// addressed to it — newest first (text and SOS unless [types] is given).
  /// Messages this phone only carried for others are left out, as they are
  /// on [onMessage]; before the first [start] the user is not known and
  /// they are included.
  ///
  /// This is what the mesh still needs, not an archive: a message is
  /// dropped once no copy of it could be accepted any more
  /// ([MeshConfig.maxAge] after it was created, about a day by default).
  /// Keep your own copy of what the app must not lose. Empty when
  /// [MeshConfig.persistData] is off and the app restarted.
  Future<List<MeshMessage>> getMessages(
      {int limit = 100, List<MessageType>? types}) async {
    final me = _userId;
    if (limit <= 0) return [];
    if (me == null) return _store.getMessages(limit: limit, types: types);
    // The store does not know the user: ask for more until enough are left.
    for (var ask = limit;; ask *= 2) {
      final stored = await _store.getMessages(limit: ask, types: types);
      final own = [
        for (final m in stored)
          if (m.isBroadcast || m.targetId == me || m.senderId == me) m,
      ];
      if (own.length >= limit || stored.length < ask) {
        return own.take(limit).toList();
      }
    }
  }

  /// Stored nodes.
  Future<List<MeshNode>> getNodes() => _store.getAllNodes();
}
