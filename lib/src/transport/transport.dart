import '../models/enums.dart';
import '../models/mesh_message.dart';

/// A peer in direct radio range, as one transport saw it.
///
/// BLE knows a peer only by its advertised [token] (see `PeerTokens`); the
/// router learns which user owns a token from the messages that user
/// relays. Transports that exchange identities during discovery report
/// [userId] directly.
class PeerSighting {
  const PeerSighting({
    required this.transport,
    this.token,
    this.userId,
    this.name,
    this.rssi,
  });

  final TransportType transport;
  final String? token;
  final String? userId;
  final String? name;

  /// Received signal strength in dBm, when the transport measures it.
  final int? rssi;
}

/// Contract that every transport layer implements.
///
/// The router is transport-agnostic: it hands messages to [broadcast] and
/// listens to [messages] and [sightings]. Encoding, framing and sealing are
/// done with the shared `MeshCodec`, so every transport speaks the same
/// wire format.
abstract class MeshTransport {
  /// Which transport layer this implementation represents.
  TransportType get type;

  /// Whether this transport is currently operational.
  bool get isActive;

  /// Emits [isActive] each time it changes: the radio was turned off, came
  /// back and was re-established (which can take seconds), or failed.
  Stream<bool> get activity;

  /// Valid messages received from peers (already decoded and verified).
  Stream<MeshMessage> get messages;

  /// Peers in direct range.
  Stream<PeerSighting> get sightings;

  /// Starts discovery and listening. Returns whether the transport is up.
  Future<bool> start({
    required String userId,
    required String userName,
    double? latitude,
    double? longitude,
  });

  /// Offers [message] to every peer in range except the ones it already
  /// travelled through and the ones in [delivered] (peer keys this
  /// transport returned for the same message earlier). Returns the keys of
  /// the peers that accepted it now. Keys are transport-specific (a BLE
  /// token or address, a nearby user id) and only meaningful to the same
  /// transport.
  Future<Set<String>> broadcast(MeshMessage message, {Set<String> delivered = const {}});

  /// Updates the position some transports advertise during discovery.
  Future<void> updateLocation(double latitude, double longitude);

  /// Signals that undelivered messages are waiting. Transports that
  /// duty-cycle discovery hunt for peers harder while this holds: a radio
  /// that sleeps most of each cycle cannot carry a queued SOS.
  void setUrgentDiscovery(bool urgent);

  /// Stops discovery and closes links; [start] may be called again.
  Future<void> stop();

  /// Releases all resources; the instance cannot be reused.
  Future<void> dispose();
}
