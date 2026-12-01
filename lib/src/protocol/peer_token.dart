import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

/// What a node puts in its BLE advertisement: a network tag and a peer
/// token, both derived from the user id and — when there is one — the
/// network key.
///
/// - The **network tag** (2 bytes) lets nodes ignore peers of other networks
///   (other teams, other apps on the same UUID) instead of writing messages
///   into them that they would silently discard.
/// - The **peer token** (6 bytes) is what tells two sightings of the same
///   phone apart from two different phones, since a peer's BLE address
///   rotates. With a key it is `HMAC(key, userId)`: outsiders cannot derive
///   a rescuer's token from their user id and track the phone. Without a key
///   it is a plain hash, and anyone who knows the id can compute it.
///
/// Advertisements are unauthenticated by nature: a token can be copied and
/// replayed to fake presence. Presence only turns into a *named* node once
/// sealed traffic from that user has been seen.
class PeerTokens {
  PeerTokens(List<int>? networkKey)
      : _key = networkKey == null ? null : SecretKeyData(networkKey),
        _netTagBytes = _deriveNetTag(networkKey) {
    netTag = _hex(_netTagBytes);
  }

  /// Token length in bytes.
  static const length = 6;

  /// Prefix of the advertised local name on iOS (where advertisements
  /// cannot carry service data): `MSH3` + 4 hex (tag) + 12 hex (token).
  static const namePrefix = 'MSH3';

  /// Version byte in front of tag and token in Android service data.
  static const dataVersion = 3;

  static final _hmac = DartHmac.sha256();
  static const _sha = DartSha256();

  final SecretKeyData? _key;
  final List<int> _netTagBytes;
  final _cache = <String, List<int>>{};

  /// This network's tag as 4 lowercase hex digits.
  late final String netTag;

  /// The token of [userId] as 12 lowercase hex digits.
  String of(String userId) => _hex(bytesOf(userId));

  /// The token of [userId] as bytes.
  List<int> bytesOf(String userId) {
    final hit = _cache[userId];
    if (hit != null) return hit;
    // Peers choose the ids we hash: bound the cache instead of trusting them.
    if (_cache.length >= 2048) _cache.clear();
    return _cache[userId] = _derive('peer:$userId').sublist(0, length);
  }

  /// Service data advertised on Android for [userId].
  List<int> serviceData(String userId) => [dataVersion, ..._netTagBytes, ...bytesOf(userId)];

  /// Local name advertised on iOS for [userId].
  String advertisedName(String userId) => '$namePrefix$netTag${of(userId)}';

  /// Extracts the network tag and token from an advertisement: Android
  /// peers put them in the service data of the mesh service, iOS peers in
  /// the local name. Returns `null` when the advertisement carries none
  /// (e.g. an iOS app in the background, whose name iOS strips) or is from
  /// another protocol version.
  static ({String net, String token})? parse({required String name, List<int>? serviceData}) {
    if (serviceData != null &&
        serviceData.length == 1 + 2 + length &&
        serviceData[0] == dataVersion) {
      return (net: _hex(serviceData.sublist(1, 3)), token: _hex(serviceData.sublist(3)));
    }
    if (name.length == namePrefix.length + 4 + 2 * length && name.startsWith(namePrefix)) {
      final hex = name.substring(namePrefix.length).toLowerCase();
      if (_hexPattern.hasMatch(hex)) {
        return (net: hex.substring(0, 4), token: hex.substring(4));
      }
    }
    return null;
  }

  static final _hexPattern = RegExp(r'^[0-9a-f]+$');

  List<int> _derive(String label) {
    final key = _key;
    final data = utf8.encode('flutter_mesh_network/$label');
    return key == null
        ? _sha.hashSync(data).bytes
        : _hmac.calculateMacSync(data, secretKeyData: key, nonce: const []).bytes;
  }

  static List<int> _deriveNetTag(List<int>? key) {
    if (key == null) return const [0, 0]; // the open network
    return DartHmac.sha256()
        .calculateMacSync(utf8.encode('flutter_mesh_network/net'),
            secretKeyData: SecretKeyData(key), nonce: const [])
        .bytes
        .sublist(0, 2);
  }

  static String _hex(List<int> bytes) =>
      [for (final b in bytes) b.toRadixString(16).padLeft(2, '0')].join();
}
