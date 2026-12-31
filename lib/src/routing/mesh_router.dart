import 'dart:async';
import 'dart:convert';
import 'dart:math';

import '../config.dart';
import '../logger.dart';
import '../models/enums.dart';
import '../models/mesh_message.dart';
import '../models/mesh_node.dart';
import '../protocol/frame.dart';
import '../protocol/peer_token.dart';
import '../storage/mesh_store.dart';
import '../transport/transport.dart';
import '../transport/transport_selector.dart';
import 'seen_ids.dart';

/// A message this node keeps offering to peers until it expires, with the
/// transport keys that already accepted it.
class _Pending {
  _Pending(this.message);

  final MeshMessage message;
  final delivered = <String>{};

  /// Reported on `MeshRouter.accepted` already.
  bool announced = false;

  /// The retry round that offered it last (see `MeshRouter._retryPending`).
  int offered = 0;

  /// Whether a peer whose identity is known accepted it. Keys starting with
  /// `?` are peers a transport could not identify (see
  /// [MeshTransport.broadcast]); they may belong to another network.
  bool get reached => delivered.any((k) => !k.startsWith('?'));
}

/// Routing engine: ties transports, storage and controlled flooding
/// together. Internal — apps use it through `MeshNetwork`.
///
/// - Every message is processed once (synchronous duplicate check by id,
///   remembered until a copy could no longer be accepted anyway).
/// - A message is offered to every peer in range at once, then kept and
///   offered to each peer that appears later, until it expires
///   (store-and-forward by gossip). Live messages are restored from the
///   store on start, so a restart does not lose them.
/// - Nodes are keyed by user id. A BLE sighting only carries a token; the
///   owner of a token is learnt from the messages that user relays.
class MeshRouter {
  /// Creates a router over [transports]; nothing runs until [start].
  MeshRouter({
    required MeshConfig config,
    required List<MeshTransport> transports,
    required MeshStore store,
    required PeerTokens tokens,
    TransportSelector selector = const TransportSelector(),
    DateTime Function()? clock,
  })  : _config = config,
        _transports = transports,
        _store = store,
        _tokens = tokens,
        _selector = selector,
        _now = clock ?? DateTime.now,
        _strategy = config.strategy;

  final MeshConfig _config;
  final List<MeshTransport> _transports;
  final MeshStore _store;
  final PeerTokens _tokens;
  final TransportSelector _selector;
  final DateTime Function() _now;

  /// Messages kept for gossip; beyond this the least urgent go.
  static const _maxQueued = 500;

  /// Messages a retry round offers first, by urgency, so a newcomer is not
  /// flooded with hundreds of old beacons before it gets the SOS. As many
  /// again come from the rest of the queue, in turns.
  static const _offerBudget = 20;

  /// Live messages re-queued from the store on start.
  static const _restoreLimit = 200;

  /// Neighbours not heard from for this long are out of range.
  static const _neighbourTimeout = Duration(minutes: 3);

  /// Gap between queue flushes triggered by peer sightings.
  static const _flushGap = Duration(seconds: 2);

  /// Persisted node state is refreshed at most this often per node, unless
  /// something meaningful (name, status, position) changed.
  static const _persistGap = Duration(minutes: 1);

  static final _random = Random.secure();

  String? _userId;
  String _userName = '';
  TransportStrategy _strategy;
  TransportStrategy? _preEmergencyStrategy;
  double? _batteryLevel;
  bool _running = false;
  bool _disposed = false;

  final _seen = SeenIds(8192);
  final _queue = <_Pending>[];
  final _nodes = <String, MeshNode>{};
  final _persistedAt = <String, DateTime>{};
  final _tokenOwners = <String, String>{};
  final _neighbours = <String, DateTime>{};

  /// Newest SOS or cancel per sender, by the sender's clock: a late copy of
  /// an old SOS must not overwrite its newer cancellation.
  final _sosClock = <String, int>{};

  /// The same for positions: an older one must not replace a newer one.
  final _positionClock = <String, int>{};

  final _messageStream = StreamController<MeshMessage>.broadcast();
  final _acceptedStream = StreamController<MeshMessage>.broadcast();
  final _nodeStream = StreamController<MeshNode>.broadcast();
  final _subscriptions = <StreamSubscription<Object?>>[];
  Timer? _retryTimer;
  Duration? _retryEvery;
  Timer? _cleanupTimer;
  Timer? _flushTimer;
  DateTime? _lastFlush;
  bool _flushing = false;
  bool _flushAgain = false;
  int _round = 0;

  /// Messages this node received (addressed to it or to everyone) and the
  /// ones it sent itself.
  Stream<MeshMessage> get messages => _messageStream.stream;

  /// This node's own messages, each when its first identified peer accepted
  /// it.
  Stream<MeshMessage> get accepted => _acceptedStream.stream;

  /// Whether an identified peer has accepted the message this node carries
  /// under [messageId].
  bool isAccepted(String messageId) =>
      _queue.any((p) => p.message.id == messageId && p.reached);

  /// Node discovery and update events.
  Stream<MeshNode> get nodes => _nodeStream.stream;

  /// Unmodifiable snapshot of all known nodes, keyed by user id.
  Map<String, MeshNode> get knownNodes => Map.unmodifiable(_nodes);

  /// Known nodes heard from within the last five minutes.
  int get onlineNodeCount => _nodes.values.where((n) => n.isOnline()).length;

  /// Peers in direct radio range right now, identified or not.
  int get neighbourCount {
    final cutoff = _now().subtract(_neighbourTimeout);
    return _neighbours.values.where((t) => t.isAfter(cutoff)).length;
  }

  /// This user's own live messages no identified peer has accepted yet.
  int get pendingCount {
    final now = _now();
    return _queue.where((p) => _waits(p) && !p.message.isExpiredAt(now)).length;
  }

  /// Whether [p] is this user's own message, still waiting for its first
  /// identified peer. A copy carried for somebody else is not waiting: the
  /// phone it came from has it.
  bool _waits(_Pending p) => !p.reached && p.message.senderId == _userId;

  /// The active transport strategy.
  TransportStrategy get strategy => _strategy;

  // ---------------------------------------------------------------------------
  // Lifecycle
  // ---------------------------------------------------------------------------

  /// Starts routing as [userId]: restores known nodes and live messages from
  /// the store and listens to the transports.
  Future<void> start(String userId, String userName) async {
    if (_disposed) throw StateError('MeshRouter was disposed');
    if (_running) return;
    _userId = userId;
    _userName = userName;
    _running = true;
    // Before anything is read back: a phone that never runs for long would
    // otherwise never drop what it stored.
    await _cleanup();
    final now = _now();
    try {
      for (final n in await _store.getAllNodes()) {
        if (n.id != userId) _nodes.putIfAbsent(n.id, () => n);
      }
      // Store-and-forward survives a restart: live messages are offered
      // again; receivers drop the copies they already have.
      for (final m in await _store.getLiveMessages(now, limit: _restoreLimit)) {
        _seen.add(m.id, m.createdAt.add(_config.maxAge), now: now);
        _recall(m);
        final mine = m.senderId == userId || m.hasVisited(userId);
        final limit = min(m.maxHops, _config.maxHops);
        if (mine) {
          _enqueue(_Pending(m));
        } else if (m.targetId != userId && m.hopCount < limit) {
          _enqueue(_Pending(m.forwarded(userId)));
        }
      }
    } catch (e) {
      MeshLogger.error('Router', 'Could not restore state (${e.runtimeType})');
    }
    // Only now: what arrives is judged against what was restored.
    for (final t in _transports) {
      _subscriptions
        ..add(t.messages.listen(_onReceived))
        ..add(t.sightings.listen(_onSighting));
    }
    _armRetryTimer();
    _cleanupTimer =
        Timer.periodic(const Duration(minutes: 30), (_) => _cleanup());
    _updateUrgency();
    MeshLogger.mesh('Router started (${_transports.length} transports, '
        '${_queue.length} live messages)');
  }

  /// Stops routing. Live messages stay in the store for the next [start].
  Future<void> stop() async {
    if (!_running) return;
    _running = false;
    for (final s in _subscriptions) {
      // Not awaited: a cancel takes effect at once, and its future belongs
      // to the root zone — on the fake clock of a test it never completes.
      unawaited(s.cancel());
    }
    _subscriptions.clear();
    _retryTimer?.cancel();
    _retryTimer = null;
    _cleanupTimer?.cancel();
    _flushTimer?.cancel();
    _flushTimer = null;
    _queue.clear();
    _neighbours.clear();
    MeshLogger.mesh('Router stopped');
  }

  /// Stops for good and closes the streams.
  Future<void> dispose() async {
    if (_disposed) return;
    await stop();
    _disposed = true;
    // Not awaited: a close completes only when every listener has taken the
    // done event, and a paused one never does.
    unawaited(_messageStream.close());
    unawaited(_acceptedStream.close());
    unawaited(_nodeStream.close());
  }

  // ---------------------------------------------------------------------------
  // Strategy
  // ---------------------------------------------------------------------------

  /// See `MeshNetwork.setStrategy`.
  void setStrategy(TransportStrategy strategy) {
    _strategy = strategy;
    if (_running) _armRetryTimer();
    MeshLogger.mesh('Strategy: ${strategy.name}');
  }

  /// See `MeshNetwork.setBatteryLevel`.
  void setBatteryLevel(double level) {
    _batteryLevel = level.clamp(0.0, 1.0);
    if (_running) _armRetryTimer();
  }

  void _armRetryTimer() {
    final every = _selector.retryInterval(_strategy, _batteryLevel);
    // An app may report the battery every few seconds: a timer started anew
    // each time would never fire.
    if (_retryTimer != null && every == _retryEvery) return;
    _retryEvery = every;
    _retryTimer?.cancel();
    _retryTimer = Timer.periodic(every, (_) => _retryPending());
  }

  // ---------------------------------------------------------------------------
  // Outgoing
  // ---------------------------------------------------------------------------

  /// Creates a message from this node and floods it.
  Future<MeshMessage> send({
    required MessageType type,
    required MessagePriority priority,
    required String payload,
    required Duration ttl,
    String? targetId,
    double? latitude,
    double? longitude,
    int? maxHops,
  }) async {
    final userId = _userId;
    if (!_running || userId == null) {
      throw StateError('MeshNetwork is not running. Call start() first.');
    }
    if (_utf8Length(payload) > _config.maxPayloadBytes) {
      throw ArgumentError.value(payload.length, 'payload',
          'Larger than MeshConfig.maxPayloadBytes (${_config.maxPayloadBytes} B)');
    }
    if (targetId != null &&
        (targetId.isEmpty || targetId.length > MeshMessage.maxIdLength)) {
      // Every receiver would drop it as malformed.
      throw ArgumentError.value(targetId, 'targetId',
          'Must be 1–${MeshMessage.maxIdLength} characters, or null for everyone');
    }
    final now = _now();
    final message = MeshMessage(
      id: _newId(),
      senderId: userId,
      senderName: _userName,
      targetId: targetId,
      type: type,
      priority: priority,
      payload: payload,
      latitude: latitude,
      longitude: longitude,
      maxHops: min(maxHops ?? _config.maxHops, _config.maxHops),
      createdAt: now,
      expiresAt: now.add(ttl),
      visitedNodes: [userId],
    );
    _checkFits(message, now);
    _seen.add(message.id, now.add(_config.maxAge), now: now);
    await _persist(message);
    _emit(message);
    await _deliver(message);
    return message;
  }

  /// Switches to the emergency strategy and floods an SOS.
  Future<MeshMessage> sendSos(double? latitude, double? longitude) {
    // Only when the SOS can go out: a refused one leaves nothing behind.
    if (_running && _strategy != TransportStrategy.emergency) {
      _preEmergencyStrategy = _strategy;
      setStrategy(TransportStrategy.emergency);
    }
    return send(
      type: MessageType.sos,
      priority: MessagePriority.critical,
      payload: 'SOS',
      ttl: _config.sosTtl,
      latitude: latitude,
      longitude: longitude,
    );
  }

  /// Floods the cancellation of this node's SOS and restores the strategy
  /// that was active before it.
  Future<MeshMessage> cancelSos({double? latitude, double? longitude}) async {
    final message = await send(
      type: MessageType.sosCancel,
      priority: MessagePriority.critical,
      payload: '',
      ttl: _config.sosTtl,
      latitude: latitude,
      longitude: longitude,
    );
    // Only what sendSos replaced: an emergency strategy the app chose
    // itself stays.
    final before = _preEmergencyStrategy;
    _preEmergencyStrategy = null;
    if (before != null && _strategy == TransportStrategy.emergency) {
      setStrategy(before);
    }
    return message;
  }

  /// Floods a location beacon (three hops: it is only of local interest).
  Future<MeshMessage> broadcastLocation(double latitude, double longitude) {
    // This device's newest position is the one it sends last, whatever its
    // clock says (it may have been set back since the one still waiting).
    _queue.removeWhere((p) =>
        p.message.type == MessageType.beacon && p.message.senderId == _userId);
    return send(
      type: MessageType.beacon,
      priority: MessagePriority.low,
      payload: '',
      ttl: const Duration(minutes: 10),
      latitude: latitude,
      longitude: longitude,
      maxHops: 3,
    );
  }

  // ---------------------------------------------------------------------------
  // Incoming
  // ---------------------------------------------------------------------------

  Future<void> _onReceived(MeshMessage message) async {
    final userId = _userId;
    if (!_running || userId == null) return;
    final now = _now();
    // Remembered until no copy could be accepted anyway, so a captured
    // frame cannot be replayed into a node that merely forgot it. What is
    // still carried is known whatever the memory of ids has dropped.
    if (!_seen.add(message.id, message.createdAt.add(_config.maxAge),
            now: now) ||
        _queue.any((p) => p.message.id == message.id)) {
      return;
    }
    if (message.isExpiredAt(now)) return;
    if (message.senderId == userId || message.hasVisited(userId)) return;

    if (!await _persist(message)) return; // seen before a restart
    if (_disposed) return;

    final sighted = _learnRoute(message);
    _updateSender(message, now);
    _markSighted(sighted);
    // Also when the mesh stopped while it was being stored: the sender was
    // told this phone has it. It is passed on after the next start.
    if (message.isBroadcast || message.targetId == userId) _emit(message);

    // Delivered whatever the hop count; relayed only within this node's limit.
    final limit = min(message.maxHops, _config.maxHops);
    if (message.targetId != userId && message.hopCount < limit) {
      await _deliver(message.forwarded(userId));
    }
    MeshLogger.mesh('Received ${message.type.name} (hop ${message.hopCount})');
  }

  /// Remembers which user owns the tokens of the previous hop and of the
  /// sender. A token is derived from the user id (and the network key), so
  /// the mapping cannot be forged; learning the sender's lets its own
  /// advertisement be recognised as soon as it is in range, even if its
  /// messages so far only arrived through relays.
  ///
  /// Returns those of them that were already sighted by their token alone
  /// (before any message named them), with that sighting's time.
  Map<String, DateTime> _learnRoute(MeshMessage message) {
    final sighted = <String, DateTime>{};
    final hop = message.lastHop;
    for (final id in {if (hop != null) hop, message.senderId}) {
      if (_tokenOwners.length >= 4096) _tokenOwners.clear();
      final token = _tokens.of(id);
      _tokenOwners[token] = id;
      // A neighbour counted by token so far is the same phone: count it once.
      final seen = _neighbours.remove(token);
      if (seen != null) {
        final had = _neighbours[id];
        _neighbours[id] = had != null && had.isAfter(seen) ? had : seen;
        sighted[id] = seen;
      }
    }
    return sighted;
  }

  /// A phone sighted by its token before its first message is the same
  /// phone: its node gets that radio contact now, not at the next sighting
  /// (which never comes if it has left meanwhile).
  void _markSighted(Map<String, DateTime> sighted) {
    for (final e in sighted.entries) {
      final node = _nodes[e.key];
      if (node == null || e.key == _userId) continue;
      final last = node.lastSighted;
      if (last != null && !e.value.isAfter(last)) continue;
      _putNode(node.copyWith(lastSighted: e.value), previous: node);
    }
  }

  void _updateSender(MeshMessage message, DateTime now) {
    final previous = _nodes[message.senderId];
    final status = _statusAfter(message, previous);
    final (latitude, longitude) = _positionAfter(message, previous);
    // A relayed copy says nothing about the sender's presence now: date it
    // by its creation (the sender's clock) rather than by its arrival.
    final heard = message.hopCount == 0 || message.createdAt.isAfter(now)
        ? now
        : message.createdAt;
    final node = MeshNode(
      id: message.senderId,
      name: message.senderName,
      status: status,
      latitude: latitude,
      longitude: longitude,
      connectionType: previous?.connectionType,
      lastSeen: previous != null && previous.lastSeen.isAfter(heard)
          ? previous.lastSeen
          : heard,
      signalStrength: previous?.signalStrength ?? 0,
      lastSighted: previous?.lastSighted,
      signalAt: previous?.signalAt,
    );
    _putNode(node, previous: previous);
  }

  /// The sender's position after [message]: the one it carries, unless a
  /// newer message has given one already. Messages do not arrive in the
  /// order they were sent: a phone that comes into range is offered the
  /// newest first.
  (double?, double?) _positionAfter(MeshMessage message, MeshNode? previous) {
    final at = message.createdAt.millisecondsSinceEpoch;
    final newest = _positionClock[message.senderId];
    if (message.latitude == null ||
        message.longitude == null ||
        (newest != null && at < newest)) {
      return (previous?.latitude, previous?.longitude);
    }
    if (_positionClock.length >= 4096) _positionClock.clear();
    _positionClock[message.senderId] = at;
    return (message.latitude, message.longitude);
  }

  /// Dates what the nodes were stored with, from a message received before
  /// a restart: without it a late copy of something older (a cancellation
  /// from before the SOS, an earlier position) would replace it.
  void _recall(MeshMessage message) {
    final at = message.createdAt.millisecondsSinceEpoch;
    if (message.type == MessageType.sos ||
        message.type == MessageType.sosCancel) {
      _sosClock.update(message.senderId, (t) => max(t, at), ifAbsent: () => at);
    }
    if (message.latitude != null && message.longitude != null) {
      _positionClock.update(message.senderId, (t) => max(t, at),
          ifAbsent: () => at);
    }
  }

  NodeStatus _statusAfter(MeshMessage message, MeshNode? previous) {
    final sticky =
        previous?.status == NodeStatus.sos ? NodeStatus.sos : NodeStatus.active;
    if (message.type != MessageType.sos &&
        message.type != MessageType.sosCancel) {
      return sticky;
    }
    final at = message.createdAt.millisecondsSinceEpoch;
    final newest = _sosClock[message.senderId];
    if (newest != null && at < newest) return sticky; // older than what we know
    if (_sosClock.length >= 4096) _sosClock.clear();
    _sosClock[message.senderId] = at;
    return message.type == MessageType.sos ? NodeStatus.sos : NodeStatus.active;
  }

  void _onSighting(PeerSighting sighting) {
    if (!_running) return;
    final now = _now();
    final owner = sighting.userId ?? _tokenOwners[sighting.token];
    // One entry per phone: a token whose owner is known counts under the
    // owner, so a peer seen on two transports is not counted twice.
    final key = owner ?? sighting.token;
    if (key != null) {
      if (_neighbours.length >= 1024) _neighbours.clear();
      if (owner != null && sighting.token != null) {
        _neighbours.remove(sighting.token);
      }
      _neighbours[key] = now;
    }
    if (owner != null && owner != _userId) {
      final previous = _nodes[owner];
      final name = sighting.name ?? previous?.name;
      if (name != null) {
        _putNode(
          MeshNode(
            id: owner,
            name: name,
            status: previous?.status ?? NodeStatus.active,
            latitude: previous?.latitude,
            longitude: previous?.longitude,
            connectionType: sighting.transport,
            lastSeen: now,
            signalStrength: sighting.rssi ?? previous?.signalStrength ?? 0,
            lastSighted: now,
            signalAt: sighting.rssi != null ? now : previous?.signalAt,
          ),
          previous: previous,
        );
      }
    }
    _flushSoon(now);
  }

  void _putNode(MeshNode node, {MeshNode? previous}) {
    _nodes[node.id] = node;
    _emitNode(node);
    final changed = previous == null ||
        previous.name != node.name ||
        previous.status != node.status ||
        previous.latitude != node.latitude ||
        previous.longitude != node.longitude;
    final last = _persistedAt[node.id];
    if (!changed &&
        last != null &&
        node.lastSeen.difference(last) < _persistGap) {
      return;
    }
    _persistedAt[node.id] = node.lastSeen;
    _store.upsertNode(node).catchError((Object e) {
      MeshLogger.error('Router', 'Could not store node (${e.runtimeType})');
    });
  }

  // ---------------------------------------------------------------------------
  // Delivery
  // ---------------------------------------------------------------------------

  /// Offers [message] to everyone in range now and keeps it for the peers
  /// that appear later.
  Future<void> _deliver(MeshMessage message) async {
    if (_outdated(message)) return;
    final pending = _Pending(message);
    await _offer(pending);
    if (_running) _announce(_enqueue(pending));
    _updateUrgency();
  }

  /// Reports one of this node's own messages once, when its first
  /// identified peer has it. After the message is queued: a listener asking
  /// [isAccepted] gets the same answer.
  void _announce(_Pending pending) {
    if (pending.announced ||
        !pending.reached ||
        pending.message.senderId != _userId) {
      return;
    }
    pending.announced = true;
    if (!_acceptedStream.isClosed) _acceptedStream.add(pending.message);
  }

  Future<void> _offer(_Pending pending) async {
    final running = {
      for (final t in _transports)
        if (t.isActive) t.type,
    };
    for (final type in _selector.select(
      message: pending.message,
      strategy: _strategy,
      batteryLevel: _batteryLevel,
      running: running,
    )) {
      // Every running transport of the type: custom ones may share a type.
      for (final transport
          in _transports.where((t) => t.type == type && t.isActive).toList()) {
        // One transport failing must not stop the others: an SOS gets every
        // road it can.
        try {
          pending.delivered.addAll(await transport.broadcast(pending.message,
              delivered: pending.delivered));
        } catch (e) {
          MeshLogger.error(
              'Router', 'Broadcast failed on ${type.name} (${e.runtimeType})');
        }
      }
    }
  }

  /// Returns the entry that stands for the message from now on.
  _Pending _enqueue(_Pending pending) {
    final existing =
        _queue.where((p) => p.message.id == pending.message.id).firstOrNull;
    if (existing != null) {
      existing.delivered.addAll(pending.delivered);
      return existing;
    }
    if (_outdated(pending.message)) return pending;
    _queue.removeWhere((p) => _sameBeacon(p.message, pending.message));
    _queue.add(pending);
    if (_queue.length <= _maxQueued) return pending;
    var worst = 0;
    for (var i = 1; i < _queue.length; i++) {
      if (_dropOrder(_queue[i], _queue[worst]) < 0) worst = i;
    }
    MeshLogger.mesh('Queue full: dropping ${_queue[worst].message.type.name}');
    _queue.removeAt(worst);
    return pending;
  }

  /// A position is news until the next one: of a user's beacons only the
  /// newest is kept for the phones that appear later.
  bool _outdated(MeshMessage message) => _queue.any((p) =>
      _sameBeacon(p.message, message) &&
      p.message.createdAt.isAfter(message.createdAt));

  static bool _sameBeacon(MeshMessage a, MeshMessage b) =>
      a.type == MessageType.beacon &&
      b.type == MessageType.beacon &&
      a.senderId == b.senderId;

  /// Over capacity, what goes first: the least urgent, of those what a
  /// peer has taken already, of those what expires soonest. An alarm is the
  /// last to go, whoever has it.
  static int _dropOrder(_Pending a, _Pending b) {
    final p = a.message.priority.index.compareTo(b.message.priority.index);
    if (p != 0) return p;
    if (a.reached != b.reached) return a.reached ? -1 : 1;
    return a.message.expiresAt.compareTo(b.message.expiresAt);
  }

  /// Every sighting is a delivery opportunity, but a burst of sightings
  /// must not turn into a broadcast storm: sightings within [_flushGap] of
  /// the last flush are coalesced into one flush when the gap ends — never
  /// dropped, or a peer that appears once right after another would wait
  /// for its next sighting.
  void _flushSoon(DateTime now) {
    if (_queue.isEmpty || _flushTimer != null) return;
    final last = _lastFlush;
    final since = last == null ? _flushGap : now.difference(last);
    // A clock that was set back says nothing about how long ago that was.
    if (since.isNegative || since >= _flushGap) {
      _flushNow(now);
    } else {
      _flushTimer = Timer(_flushGap - since, () {
        _flushTimer = null;
        if (_running) _flushNow(_now());
      });
    }
  }

  void _flushNow(DateTime now) {
    _lastFlush = now;
    unawaited(_retryPending());
  }

  Future<void> _retryPending() async {
    if (_queue.isEmpty || !_running) return;
    if (_flushing) {
      // A peer that appeared mid-flush has missed the messages offered
      // before it: go round once more when this flush ends.
      _flushAgain = true;
      return;
    }
    _flushing = true;
    try {
      do {
        _flushAgain = false;
        final now = _now();
        _queue.removeWhere((p) => p.message.isExpiredAt(now));
        final batch = [..._queue]..sort(_offerOrder);
        // The rest take turns, least recently offered first: a phone that
        // appears after a message was first delivered still gets it.
        final rest = batch.skip(_offerBudget).toList()
          ..sort((a, b) => a.offered != b.offered
              ? a.offered.compareTo(b.offered)
              : _offerOrder(a, b));
        _round++;
        for (final p in [
          ...batch.take(_offerBudget),
          ...rest.take(_offerBudget),
        ]) {
          if (!_running) break;
          // A round can take a while: what expired meanwhile stays here.
          if (p.message.isExpiredAt(_now())) continue;
          p.offered = _round;
          await _offer(p);
          if (_running) _announce(p);
        }
      } while (_flushAgain && _running);
    } finally {
      _flushing = false;
      _flushAgain = false;
      _updateUrgency();
    }
  }

  /// The most urgent first, of those what no peer has taken yet, of those
  /// the newest: a newcomer gets the alarm before any routine message,
  /// whoever has the alarm already.
  static int _offerOrder(_Pending a, _Pending b) {
    final p = b.message.priority.index.compareTo(a.message.priority.index);
    if (p != 0) return p;
    if (a.reached != b.reached) return a.reached ? 1 : -1;
    return b.message.createdAt.compareTo(a.message.createdAt);
  }

  /// Transports hunt for peers harder exactly while one of this user's own
  /// messages waits for its first identified peer.
  void _updateUrgency() {
    // Background chatter (low priority) waits for the next ordinary scan
    // window: it must not keep the radio open and drain the battery.
    final urgent = _running &&
        _queue
            .any((p) => _waits(p) && p.message.priority != MessagePriority.low);
    for (final t in _transports) {
      t.setUrgentDiscovery(urgent);
    }
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  /// Stores [message]; returns `false` if it was already stored.
  Future<bool> _persist(MeshMessage message) async {
    try {
      return await _store.insertMessage(message);
    } catch (e) {
      // History is a convenience; delivery must not depend on the disk.
      // (The error object is not logged: sqflite's includes the row.)
      MeshLogger.error('Router', 'Could not store message (${e.runtimeType})');
      return true;
    }
  }

  void _emit(MeshMessage message) {
    if (!_messageStream.isClosed) _messageStream.add(message);
  }

  void _emitNode(MeshNode node) {
    if (!_nodeStream.isClosed) _nodeStream.add(node);
  }

  Future<void> _cleanup() async {
    final now = _now();
    _neighbours.removeWhere((_, t) => now.difference(t) > _neighbourTimeout);
    final cutoff = now.subtract(_config.staleNodeThreshold);
    _nodes.removeWhere((_, n) => n.lastSeen.isBefore(cutoff));
    _persistedAt.removeWhere((id, _) => !_nodes.containsKey(id));
    try {
      await _store.deleteMessagesCreatedBefore(now.subtract(_config.maxAge));
      await _store.deleteNodesSeenBefore(cutoff);
    } catch (e) {
      MeshLogger.error('Router', 'Cleanup failed (${e.runtimeType})');
    }
  }

  /// Refuses a message that would not fit a frame. What travels is JSON:
  /// quotes, backslashes and control characters take more room there than
  /// in the string. Room is kept for what it gains on its way: the seal,
  /// and the id every relay adds to the route.
  static void _checkFits(MeshMessage message, DateTime now) {
    final encoded = utf8.encode(jsonEncode(message.toWire(now))).length;
    final growth = 64 + message.maxHops * (3 * MeshMessage.maxIdLength + 3);
    if (encoded + growth > Frame.maxBodyLength) {
      throw ArgumentError.value(message.payload.length, 'payload',
          'Too large once encoded: quotes, backslashes and control characters take more room on the wire');
    }
  }

  static int _utf8Length(String s) {
    var n = 0;
    for (final r in s.runes) {
      n += r < 0x80
          ? 1
          : r < 0x800
              ? 2
              : r < 0x10000
                  ? 3
                  : 4;
    }
    return n;
  }

  /// 128 random bits, URL-safe: unique without coordination.
  static String _newId() {
    const alphabet =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_';
    return String.fromCharCodes(List.generate(
        22, (_) => alphabet.codeUnitAt(_random.nextInt(alphabet.length))));
  }
}
