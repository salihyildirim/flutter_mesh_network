import '../models/enums.dart';
import '../models/mesh_message.dart';

/// A peer in direct radio range, as one transport saw it.
///
/// BLE knows a peer only by its advertised [token] (see `PeerTokens`); the
/// router learns which user owns a token from the messages that user
/// relays. Transports that exchange identities during discovery report
/// [userId] directly.
class PeerSighting {
  /// Creates a sighting; give [token] or [userId], whichever the transport
  /// knows.
  const PeerSighting({
    required this.transport,
    this.token,
    this.userId,
    this.name,
    this.rssi,
  });

  /// The transport that saw the peer.
  final TransportType transport;

  /// The peer's advertised token (BLE), when its user id is not known.
  final String? token;

  /// The peer's user id, when discovery reveals it.
  final String? userId;

  /// The peer's display name, when discovery reveals it.
  final String? name;

  /// Received signal strength in dBm, when the transport measures it.
  final int? rssi;
}

/// Contract that every transport layer implements — the built-in ones and
/// your own (`MeshNetwork.custom`).
///
/// The router is transport-agnostic: it hands messages to [broadcast] and
/// listens to [messages] and [sightings]. Encoding, framing and sealing are
/// done with the shared `MeshCodec`, so every transport speaks the same
/// wire format.
///
/// The mesh listens to the streams before it calls [start], takes what
/// they emit until [stop] has returned, and may call [setUrgentDiscovery]
/// while the transport is stopped.
abstract class MeshTransport {
  /// Which transport layer this implementation represents. For a custom
  /// transport it is a power class: [TransportType.ble] always carries
  /// messages, [TransportType.nearby] is skipped while the node saves power.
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

  /// Starts discovery and listening as [userId]. Returns whether the
  /// transport is up. Names and positions are not given to transports: they
  /// travel inside (sealable) messages, never in discovery data.
  Future<bool> start({required String userId});

  /// Offers [message] to every peer in range except the ones it already
  /// travelled through and the ones in [delivered] (peer keys this
  /// transport returned for the same message earlier). Returns the keys of
  /// the peers that accepted it now. Keys are transport-specific (a BLE
  /// token or address, a nearby user id) and only meaningful to the same
  /// transport. Start a key with `?` for a peer the transport could not
  /// identify as a member of this network: the message then still counts as
  /// waiting for its first peer (`MeshNetwork.pendingCount`, `isAccepted`).
  Future<Set<String>> broadcast(MeshMessage message,
      {Set<String> delivered = const {}});

  /// Signals that undelivered messages are waiting. Transports that
  /// duty-cycle discovery hunt for peers harder while this holds: a radio
  /// that sleeps most of each cycle cannot carry a queued SOS.
  void setUrgentDiscovery(bool urgent);

  /// Stops discovery and closes links; [start] may be called again.
  Future<void> stop();

  /// Releases all resources; the instance cannot be reused.
  Future<void> dispose();
}
