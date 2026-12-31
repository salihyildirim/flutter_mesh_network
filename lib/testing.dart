/// A whole mesh inside a unit test: simulated devices running the real
/// routing, queueing and encryption, with no phones and no radios.
///
/// ```dart
/// import 'package:flutter_mesh_network/flutter_mesh_network.dart';
/// import 'package:flutter_mesh_network/testing.dart';
///
/// final sim = MeshSimulator();
/// final ada = sim.device();
/// final bob = sim.device();
/// await ada.start(userId: 'ada', userName: 'Ada');
/// await bob.start(userId: 'bob', userName: 'Bob');
/// sim.connect(ada, bob); // within radio range of each other
///
/// final heard = bob.onMessage.first;
/// await ada.sendText('hello');
/// expect((await heard).payload, 'hello');
/// ```
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'flutter_mesh_network.dart';

/// Simulated radio range between simulated devices.
///
/// Each [device] is a real [MeshNetwork] on a simulated radio: messages are
/// stored, relayed, deduplicated, sealed and expired exactly as on phones.
/// What is not simulated is the radio itself — range, loss, speed and the
/// operating system's background limits need real devices.
class MeshSimulator {
  final _radios = Expando<_SimulatedRadio>();

  /// Creates a device. It is out of range of every other device until
  /// [connect], and silent until its [MeshNetwork.start].
  ///
  /// Nothing is written to disk whatever [MeshConfig.persistData] says.
  /// Dispose the device when the test ends.
  MeshNetwork device({MeshConfig config = const MeshConfig()}) {
    final radio = _SimulatedRadio(config);
    final mesh = MeshNetwork.custom(config: config, transports: [radio]);
    _radios[mesh] = radio;
    return mesh;
  }

  /// Brings [a] and [b] into radio range of each other. They discover each
  /// other at once if both are running, and otherwise when they start.
  ///
  /// A real radio keeps reporting the phones in range; the simulator reports
  /// each once. A device with more than 40 messages waiting hands over 40
  /// now and the rest in its next retry rounds (30 s apart by default).
  void connect(MeshNetwork a, MeshNetwork b) {
    final ra = _radioOf(a), rb = _radioOf(b);
    if (identical(ra, rb)) {
      throw ArgumentError('A device cannot be connected to itself');
    }
    ra.inRange.add(rb);
    rb.inRange.add(ra);
    ra.sight(rb);
    rb.sight(ra);
  }

  /// Takes [a] and [b] out of range of each other. Messages reach one from
  /// the other only through devices still connected to both, if any.
  void disconnect(MeshNetwork a, MeshNetwork b) {
    final ra = _radioOf(a), rb = _radioOf(b);
    ra.inRange.remove(rb);
    rb.inRange.remove(ra);
  }

  /// Switches [device]'s radio off or on, as turning Bluetooth off and on
  /// would: while off, [MeshNetwork.activeTransports] is empty and nothing
  /// is sent or received; what it sends meanwhile goes out when the radio
  /// is back.
  void setRadio(MeshNetwork device, {required bool on}) =>
      _radioOf(device).powered = on;

  _SimulatedRadio _radioOf(MeshNetwork mesh) =>
      _radios[mesh] ?? (throw ArgumentError('Not a device of this simulator'));
}

class _SimulatedRadio implements MeshTransport {
  _SimulatedRadio(this._config) : _codec = MeshCodec(_config);

  final MeshConfig _config;
  final MeshCodec _codec;
  final inRange = <_SimulatedRadio>{};
  final _messages = StreamController<MeshMessage>.broadcast();
  final _sightings = StreamController<PeerSighting>.broadcast();
  final _activity = StreamController<bool>.broadcast();

  String? _userId;
  bool _started = false;
  bool _powered = true;
  bool _wasActive = false;

  set powered(bool value) {
    if (_powered == value) return;
    _powered = value;
    _changed();
  }

  /// Reports a change of [isActive]; a radio that came up finds the devices
  /// in range, and they find it.
  void _changed() {
    if (isActive == _wasActive) return;
    _wasActive = isActive;
    if (!_activity.isClosed) _activity.add(isActive);
    if (!isActive) return;
    for (final other in inRange) {
      sight(other);
      other.sight(this);
    }
  }

  /// Discovers [other], if both radios are up and of one network.
  void sight(_SimulatedRadio other) {
    final id = other._userId;
    if (!isActive ||
        !other.isActive ||
        id == null ||
        !_sameNetwork(other) ||
        _sightings.isClosed) {
      return;
    }
    _sightings.add(PeerSighting(transport: TransportType.ble, userId: id));
  }

  /// Real radios neither count nor write to another network's devices:
  /// they tell them apart by the network key before any message is
  /// exchanged.
  bool _sameNetwork(_SimulatedRadio other) =>
      listEquals(_config.networkKey, other._config.networkKey);

  @override
  TransportType get type => TransportType.ble;

  @override
  bool get isActive => _started && _powered;

  @override
  Stream<bool> get activity => _activity.stream;

  @override
  Stream<MeshMessage> get messages => _messages.stream;

  @override
  Stream<PeerSighting> get sightings => _sightings.stream;

  @override
  Future<bool> start({required String userId}) async {
    _userId = userId;
    _started = true;
    _changed();
    return isActive;
  }

  @override
  Future<Set<String>> broadcast(MeshMessage message,
      {Set<String> delivered = const {}}) async {
    final accepted = <String>{};
    if (!isActive) return accepted;
    Uint8List? body;
    for (final peer in inRange.toList()) {
      final id = peer._userId;
      if (!peer.isActive || id == null || !_sameNetwork(peer)) continue;
      if (message.hasVisited(id) || delivered.contains(id)) continue;
      body ??=
          Uint8List.sublistView(_codec.encode(message), Frame.headerLength);
      final frame = body;
      accepted.add(id);
      // Delivered asynchronously, as over a radio.
      scheduleMicrotask(() => peer._hear(frame));
    }
    return accepted;
  }

  void _hear(Uint8List body) {
    if (!isActive || _messages.isClosed) return;
    final message = _codec.decode(body);
    if (message != null) _messages.add(message);
  }

  @override
  void setUrgentDiscovery(bool urgent) {}

  @override
  Future<void> stop() async {
    _started = false;
    _changed();
  }

  @override
  Future<void> dispose() async {
    _started = false;
    for (final other in inRange) {
      other.inRange.remove(this);
    }
    inRange.clear();
    await _messages.close();
    await _sightings.close();
    await _activity.close();
  }
}
