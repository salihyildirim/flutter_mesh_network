import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_mesh_network/flutter_mesh_network.dart';
import 'package:flutter_mesh_network/src/protocol/peer_token.dart';

/// A simulated radio medium: which fake radios hear each other.
class FakeAir {
  final _links = <FakeRadio, Set<FakeRadio>>{};

  void link(FakeRadio a, FakeRadio b) {
    (_links[a] ??= {}).add(b);
    (_links[b] ??= {}).add(a);
  }

  void unlink(FakeRadio a, FakeRadio b) {
    _links[a]?.remove(b);
    _links[b]?.remove(a);
  }

  Set<FakeRadio> neighbours(FakeRadio r) => _links[r] ?? const {};
}

/// A transport that delivers real encoded frames through [FakeAir].
class FakeRadio implements MeshTransport {
  FakeRadio(this.air, MeshConfig config, {DateTime Function()? clock})
      : codec = MeshCodec(config),
        tokens = PeerTokens(config.networkKey),
        clock = clock ?? DateTime.now;

  final FakeAir air;
  final MeshCodec codec;
  final PeerTokens tokens;

  /// This device's clock: frames are encoded and aged by it.
  final DateTime Function() clock;
  final _in = StreamController<MeshMessage>.broadcast();
  final _seen = StreamController<PeerSighting>.broadcast();

  String? userId;
  bool urgent = false;

  /// The radio is up; switching it (Bluetooth off/on) reports on [activity].
  bool get active => _active;
  set active(bool value) {
    if (value == _active) return;
    _active = value;
    if (!_activity.isClosed) _activity.add(value);
  }

  bool _active = false;
  final _activity = StreamController<bool>.broadcast();
  int broadcasts = 0;

  /// Frames this radio put on the air, as they travelled.
  final frames = <Uint8List>[];

  /// When set, frames arrive at peers with this receive time.
  DateTime? receiveClock;

  /// When set, writes stall until it completes (a slow radio). The peers a
  /// write goes to are the ones known when it started.
  Completer<void>? gate;

  @override
  TransportType get type => TransportType.ble;

  @override
  bool get isActive => active;

  @override
  Stream<bool> get activity => _activity.stream;

  @override
  Stream<MeshMessage> get messages => _in.stream;

  @override
  Stream<PeerSighting> get sightings => _seen.stream;

  @override
  Future<bool> start({
    required String userId,
    required String userName,
    double? latitude,
    double? longitude,
  }) async {
    this.userId = userId;
    active = true;
    return true;
  }

  @override
  Future<Set<String>> broadcast(MeshMessage message, {Set<String> delivered = const {}}) async {
    broadcasts++;
    final peers = air.neighbours(this).toList();
    final g = gate;
    if (g != null) await g.future;
    final accepted = <String>{};
    for (final peer in peers) {
      final id = peer.userId;
      if (!peer.active || id == null || message.hasVisited(id) || delivered.contains(id)) continue;
      final frame = codec.encode(message, now: clock());
      frames.add(frame);
      accepted.add(id);
      // Delivered asynchronously, as a radio would.
      scheduleMicrotask(() => peer.hear(Uint8List.sublistView(frame, Frame.headerLength)));
    }
    return accepted;
  }

  /// A frame body arrives from the air.
  void hear(List<int> body) {
    final m = codec.decode(body, receivedAt: receiveClock ?? clock());
    if (m != null && !_in.isClosed) _in.add(m);
  }

  /// Simulates discovering [other] by its advertisement.
  void sight(FakeRadio other, {int? rssi = -60}) => _seen.add(PeerSighting(
        transport: TransportType.ble,
        token: tokens.of(other.userId!),
        rssi: rssi,
      ));

  @override
  Future<void> updateLocation(double latitude, double longitude) async {}

  @override
  void setUrgentDiscovery(bool urgent) => this.urgent = urgent;

  @override
  Future<void> stop() async => active = false;

  @override
  Future<void> dispose() async {
    active = false;
    await _in.close();
    await _seen.close();
    await _activity.close();
  }
}

/// One simulated device: a [MeshNetwork] on a [FakeRadio]. [clock] is the
/// device's clock (e.g. a phone whose clock is hours off).
class Node {
  Node(this.air, this.id, {MeshConfig config = const MeshConfig(), DateTime Function()? clock})
      : radio = FakeRadio(air, config, clock: clock) {
    mesh = MeshNetwork.custom(config: config, transports: [radio], clock: clock);
    mesh.onMessage.listen((m) {
      if (m.senderId != id) received.add(m);
    });
  }

  final FakeAir air;
  final String id;
  final FakeRadio radio;
  late final MeshNetwork mesh;
  final received = <MeshMessage>[];

  Future<void> start() => mesh.start(userId: id, userName: 'User $id');
}

/// Lets microtasks and zero-delay timers run until the simulation is quiet.
Future<void> settle() async {
  for (var i = 0; i < 50; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}
