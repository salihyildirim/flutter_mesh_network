import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'enums.dart';
import 'parse_helpers.dart';

/// An immutable message that travels through the mesh network.
///
/// Messages are routed by controlled flooding: every node that receives a
/// message hands it to its own neighbours, incrementing [hopCount] and
/// appending its id to [visitedNodes]. Duplicates are dropped by [id].
@immutable
class MeshMessage {
  /// Unique identifier for this message.
  final String id;

  /// The id of the node that originally created this message.
  final String senderId;

  /// Human-readable display name of the sender.
  final String senderName;

  /// Optional recipient node id; `null` means broadcast.
  ///
  /// Directed messages still travel by flooding (relays must carry them),
  /// but only the recipient's [MeshNetwork.onMessage] reports them. Without
  /// a network key relays can read them, so do not treat them as private.
  final String? targetId;

  /// The semantic type of this message (text, SOS, beacon, etc.).
  final MessageType type;

  /// Routing priority level for this message.
  final MessagePriority priority;

  /// The message body or content.
  final String payload;

  /// Sender latitude at the time of creation, if available.
  final double? latitude;

  /// Sender longitude at the time of creation, if available.
  final double? longitude;

  /// Number of hops this message has traversed so far.
  final int hopCount;

  /// The sender's hop limit. Each relay also applies its own
  /// `MeshConfig.maxHops` before relaying again.
  final int maxHops;

  /// When the sender created this message, by the sender's clock.
  ///
  /// Phones in a disaster area may disagree about the time: use this for
  /// display and ordering of one sender's messages, never for expiry.
  final DateTime createdAt;

  /// When this device stops storing and forwarding the message, by this
  /// device's clock. On the wire the remaining lifetime travels as a
  /// duration, so clock differences between devices cannot shorten or
  /// stretch it; the receiver also caps it by the message's age (see
  /// `MeshConfig.maxClockSkew`).
  final DateTime expiresAt;

  /// Ids of nodes that have already processed this copy, sender first.
  final List<String> visitedNodes;

  /// Creates a message. Apps do not build messages themselves: they come out
  /// of `MeshNetwork.sendText`, `sendSos`, `sendCommand` and `onMessage`.
  const MeshMessage({
    required this.id,
    required this.senderId,
    required this.senderName,
    this.targetId,
    required this.type,
    required this.priority,
    required this.payload,
    this.latitude,
    this.longitude,
    this.hopCount = 0,
    this.maxHops = 10,
    required this.createdAt,
    required this.expiresAt,
    this.visitedNodes = const [],
  });

  // ---------------------------------------------------------------------------
  // Queries
  // ---------------------------------------------------------------------------

  /// Whether the message's TTL has elapsed.
  bool get isExpired => isExpiredAt(DateTime.now());

  /// Whether the message's TTL has elapsed at [now].
  bool isExpiredAt(DateTime now) => !now.isBefore(expiresAt);

  /// Whether the message has no specific target (broadcast).
  bool get isBroadcast => targetId == null;

  /// Whether the sender's hop limit still allows forwarding.
  @Deprecated('Not what decides relaying: every node applies its own '
      'MeshConfig.maxHops as well. Will be removed in 0.3.0.')
  bool get canForward => hopCount < maxHops && !isExpired;

  /// Whether [nodeId] has already processed this copy of the message.
  bool hasVisited(String nodeId) => visitedNodes.contains(nodeId);

  /// The node this copy was received from (the last relay), if any.
  String? get lastHop => visitedNodes.isEmpty ? null : visitedNodes.last;

  // ---------------------------------------------------------------------------
  // Transformations
  // ---------------------------------------------------------------------------

  /// Returns a copy with an incremented hop and [nodeId] added to the
  /// visited list. Use this before re-broadcasting a received message.
  MeshMessage forwarded(String nodeId) => MeshMessage(
        id: id,
        senderId: senderId,
        senderName: senderName,
        targetId: targetId,
        type: type,
        priority: priority,
        payload: payload,
        latitude: latitude,
        longitude: longitude,
        hopCount: hopCount + 1,
        maxHops: maxHops,
        createdAt: createdAt,
        expiresAt: expiresAt,
        visitedNodes: [...visitedNodes, nodeId],
      );

  // ---------------------------------------------------------------------------
  // Serialization
  // ---------------------------------------------------------------------------

  /// Converts this message to a JSON-compatible map (local representation
  /// with absolute timestamps; see [toWire] for what travels between
  /// devices).
  Map<String, dynamic> toJson() => {
        'id': id,
        'senderId': senderId,
        'senderName': senderName,
        if (targetId != null) 'targetId': targetId,
        'type': type.name,
        'priority': priority.name,
        'payload': payload,
        if (latitude != null) 'latitude': latitude,
        if (longitude != null) 'longitude': longitude,
        'hopCount': hopCount,
        'maxHops': maxHops,
        'createdAt': createdAt.toIso8601String(),
        'expiresAt': expiresAt.toIso8601String(),
        'visitedNodes': visitedNodes,
      };

  /// Creates a [MeshMessage] from a JSON map (as produced by [toJson]).
  factory MeshMessage.fromJson(Map<String, dynamic> json) {
    return MeshMessage(
      id: json['id'] as String,
      senderId: json['senderId'] as String,
      senderName: json['senderName'] as String,
      targetId: json['targetId'] as String?,
      type: parseEnum(json['type'], MessageType.values, MessageType.text),
      priority: parseEnum(
          json['priority'], MessagePriority.values, MessagePriority.normal),
      payload: json['payload'] as String,
      latitude: (json['latitude'] as num?)?.toDouble(),
      longitude: (json['longitude'] as num?)?.toDouble(),
      hopCount: json['hopCount'] as int? ?? 0,
      maxHops: json['maxHops'] as int? ?? 10,
      createdAt: DateTime.parse(json['createdAt'] as String),
      expiresAt: DateTime.parse(json['expiresAt'] as String),
      visitedNodes: _parseVisitedNodes(json['visitedNodes']),
    );
  }

  /// Decodes [visitedNodes] from either a JSON list or a JSON-encoded string
  /// (as stored in SQLite).
  static List<String> _parseVisitedNodes(dynamic raw) {
    if (raw is List) return List<String>.from(raw);
    if (raw is String) return List<String>.from(jsonDecode(raw) as List);
    return const [];
  }

  /// Serializes for SQLite storage (enums as indices, [visitedNodes] as a
  /// JSON string).
  Map<String, dynamic> toDbMap() {
    final map = toJson();
    map['type'] = type.index;
    map['priority'] = priority.index;
    map['visitedNodes'] = jsonEncode(visitedNodes);
    return map;
  }

  /// The compact form that travels between devices. The lifetime goes as
  /// the time remaining at [now], not as a timestamp.
  Map<String, dynamic> toWire(DateTime now) => {
        'id': id,
        'from': senderId,
        'name': senderName,
        if (targetId != null) 'to': targetId,
        'type': type.name,
        'pri': priority.name,
        'body': payload,
        if (latitude != null) 'lat': latitude,
        if (longitude != null) 'lng': longitude,
        'hop': hopCount,
        'max': maxHops,
        'at': createdAt.millisecondsSinceEpoch,
        'ttl': expiresAt.difference(now).inMilliseconds,
        'via': visitedNodes,
      };

  /// Parses and validates a message received from another device.
  ///
  /// Anything a peer sends is untrusted: types are checked strictly,
  /// unknown message types are rejected (instead of being mistaken for
  /// text), sizes are bounded, the lifetime is clamped to [maxTtl] and the
  /// message must have been created within [maxTtl] + [maxClockSkew] by
  /// the receiver's clock (and not in the future beyond [maxClockSkew]),
  /// which bounds replay of captured frames. Throws [FormatException] when
  /// invalid.
  factory MeshMessage.fromWire(
    Map<String, dynamic> json, {
    required DateTime receivedAt,
    required Duration maxTtl,
    required Duration maxClockSkew,
    required int maxPayloadBytes,
  }) {
    T field<T>(String key) {
      final v = json[key];
      if (v is T) return v;
      throw FormatException('Invalid field "$key"');
    }

    String text(String key, int maxLength) {
      final v = field<String>(key);
      if (v.length > maxLength) throw FormatException('Field "$key" too long');
      return v;
    }

    double? coordinate(String key, double limit) {
      final v = json[key];
      if (v == null) return null;
      if (v is! num || !v.isFinite || v.abs() > limit) {
        throw FormatException('Invalid field "$key"');
      }
      return v.toDouble();
    }

    final id = text('id', maxIdLength);
    final from = text('from', maxIdLength);
    if (id.isEmpty || from.isEmpty) throw const FormatException('Empty id');
    final to = json['to'];
    if (to != null &&
        (to is! String || to.isEmpty || to.length > maxIdLength)) {
      throw const FormatException('Invalid field "to"');
    }

    final type = MessageType.values.asNameMap()[json['type']];
    final priority = MessagePriority.values.asNameMap()[json['pri']];
    if (type == null || priority == null) {
      throw const FormatException('Unknown message type or priority');
    }

    final body = field<String>('body');
    if (utf8.encode(body).length > maxPayloadBytes) {
      throw const FormatException('Payload too large');
    }

    final hop = field<int>('hop');
    final max = field<int>('max');
    final ttl = field<int>('ttl');
    if (hop < 0 || max < 1 || max > maxHopsCap || ttl <= 0) {
      throw const FormatException('Invalid hop count or lifetime');
    }
    if (hop > max) throw const FormatException('Hop limit exceeded');

    final via = field<List<dynamic>>('via');
    if (via.length > max + 1) throw const FormatException('Route too long');
    final visited = <String>[
      for (final v in via)
        if (v is String && v.isNotEmpty && v.length <= maxIdLength)
          v
        else
          throw const FormatException('Invalid route entry'),
    ];

    final createdAt = DateTime.fromMillisecondsSinceEpoch(field<int>('at'));
    if (createdAt.isAfter(receivedAt.add(maxClockSkew))) {
      throw const FormatException('Created in the future');
    }
    final maxAge = maxTtl + maxClockSkew;
    if (createdAt.isBefore(receivedAt.subtract(maxAge))) {
      throw const FormatException('Too old');
    }
    final byLifetime = receivedAt.add(Duration(
        milliseconds:
            ttl < maxTtl.inMilliseconds ? ttl : maxTtl.inMilliseconds));
    final byAge = createdAt.add(maxAge);

    return MeshMessage(
      id: id,
      senderId: from,
      senderName: text('name', maxNameLength),
      targetId: to as String?,
      type: type,
      priority: priority,
      payload: body,
      latitude: coordinate('lat', 90),
      longitude: coordinate('lng', 180),
      hopCount: hop,
      maxHops: max,
      createdAt: createdAt,
      expiresAt: byLifetime.isBefore(byAge) ? byLifetime : byAge,
      visitedNodes: List.unmodifiable(visited),
    );
  }

  /// Absolute ceiling for a sender's hop limit on the wire.
  static const maxHopsCap = 64;

  /// Longest user id a receiver accepts, in UTF-16 code units
  /// ([String.length]). [MeshNetwork.start] refuses a longer one.
  static const maxIdLength = 128;

  /// Longest user name a receiver accepts, in UTF-16 code units.
  static const maxNameLength = 128;

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is MeshMessage && other.id == id;

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() =>
      'MeshMessage(id: $id, type: ${type.name}, hops: $hopCount/$maxHops)';
}
