import 'dart:math' as math;

import 'enums.dart';
import 'parse_helpers.dart';

/// Another device of this mesh, as this device knows it.
///
/// A node appears once a message from it has arrived (directly or through
/// relays): that is where its [id] and [name] come from. Immutable; every
/// update arrives as a new object on `MeshNetwork.onNodeChanged`.
class MeshNode {
  /// The user id the node was started with (`MeshNetwork.start`).
  final String id;

  /// Display name the node was started with.
  final String name;

  /// Whether the node has an SOS out.
  final NodeStatus status;

  /// Last position the node sent (SOS, beacon), if any.
  final double? latitude;

  /// Last position the node sent (SOS, beacon), if any.
  final double? longitude;

  /// The transport this node was last in direct contact over; `null` when
  /// it has only been heard through relays.
  final TransportType? connectionType;

  /// When this node was last heard from, directly or through a relay (then
  /// dated by when the relayed message was created).
  final DateTime lastSeen;

  /// Received signal strength indicator (RSSI) in dBm, measured at
  /// [signalAt] (0 if never measured).
  final int signalStrength;

  /// When this node was last in direct radio contact — its own BLE
  /// advertisement, or a link with it — as opposed to [lastSeen], which a
  /// relayed message also moves. `null` until then. Live state: not stored.
  final DateTime? lastSighted;

  /// When [signalStrength] was measured. A link proves contact without
  /// measuring the signal, so this can be older than [lastSighted].
  final DateTime? signalAt;

  /// Creates a node record.
  const MeshNode({
    required this.id,
    required this.name,
    this.status = NodeStatus.active,
    this.latitude,
    this.longitude,
    this.connectionType,
    required this.lastSeen,
    this.signalStrength = 0,
    this.lastSighted,
    this.signalAt,
  });

  /// Whether the node was seen within the last [threshold] (default 5 min).
  bool isOnline({Duration threshold = const Duration(minutes: 5)}) =>
      DateTime.now().difference(lastSeen) < threshold;

  /// Haversine distance in meters to [other], or `null` if either
  /// node lacks coordinates.
  double? distanceTo(MeshNode other) {
    final lat1 = latitude;
    final lng1 = longitude;
    final lat2 = other.latitude;
    final lng2 = other.longitude;
    if (lat1 == null || lng1 == null || lat2 == null || lng2 == null) {
      return null;
    }
    return _haversine(lat1, lng1, lat2, lng2);
  }

  /// Returns a copy of this node with the given fields replaced.
  MeshNode copyWith({
    NodeStatus? status,
    double? latitude,
    double? longitude,
    TransportType? connectionType,
    DateTime? lastSeen,
    int? signalStrength,
    DateTime? lastSighted,
    DateTime? signalAt,
  }) {
    return MeshNode(
      id: id,
      name: name,
      status: status ?? this.status,
      latitude: latitude ?? this.latitude,
      longitude: longitude ?? this.longitude,
      connectionType: connectionType ?? this.connectionType,
      lastSeen: lastSeen ?? this.lastSeen,
      signalStrength: signalStrength ?? this.signalStrength,
      lastSighted: lastSighted ?? this.lastSighted,
      signalAt: signalAt ?? this.signalAt,
    );
  }

  // ---------------------------------------------------------------------------
  // Serialization
  // ---------------------------------------------------------------------------

  /// Converts this node to a JSON-compatible map. Live state ([lastSighted],
  /// [signalAt]) is left out: it means nothing after a restart.
  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'status': status.name,
        if (latitude != null) 'latitude': latitude,
        if (longitude != null) 'longitude': longitude,
        if (connectionType != null) 'connectionType': connectionType!.name,
        'lastSeen': lastSeen.toIso8601String(),
        'signalStrength': signalStrength,
      };

  /// Serializes for SQLite storage (enums as integer indices).
  Map<String, dynamic> toDbMap() {
    final map = toJson();
    map['status'] = status.index;
    map['connectionType'] = connectionType?.index;
    return map;
  }

  /// Creates a [MeshNode] from a JSON map (as produced by [toJson]).
  factory MeshNode.fromJson(Map<String, dynamic> json) {
    return MeshNode(
      id: json['id'] as String,
      name: json['name'] as String,
      status: parseEnum(json['status'], NodeStatus.values, NodeStatus.active),
      latitude: (json['latitude'] as num?)?.toDouble(),
      longitude: (json['longitude'] as num?)?.toDouble(),
      connectionType: json['connectionType'] != null
          ? parseEnum(
              json['connectionType'], TransportType.values, TransportType.ble)
          : null,
      lastSeen: json['lastSeen'] != null
          ? DateTime.parse(json['lastSeen'] as String)
          : DateTime.now(),
      signalStrength: json['signalStrength'] as int? ?? 0,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is MeshNode && other.id == id;

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() => 'MeshNode($name, ${connectionType?.name ?? "?"}, '
      'rssi: $signalStrength)';

  // ---------------------------------------------------------------------------
  // Private
  // ---------------------------------------------------------------------------

  static double _haversine(double lat1, double lng1, double lat2, double lng2) {
    const r = 6371000.0; // Earth radius in meters
    final dLat = _rad(lat2 - lat1);
    final dLng = _rad(lng2 - lng1);
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(_rad(lat1)) *
            math.cos(_rad(lat2)) *
            math.sin(dLng / 2) *
            math.sin(dLng / 2);
    return r * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
  }

  static double _rad(double deg) => deg * math.pi / 180;
}
