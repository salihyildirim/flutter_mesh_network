import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

/// How a node identifies itself over BLE without revealing who it is: a
/// network tag and a peer token, both derived from the user id and — when
/// there is one — the network key.
///
/// - The **network tag** (2 bytes) lets nodes ignore peers of other networks
///   (other teams, other apps on the same UUID) instead of writing messages
///   into them that they would silently discard.
/// - The **peer token** (4 bytes) is what tells two sightings of the same
///   phone apart from two different phones, since a peer's BLE address
///   rotates. With a key it is `HMAC(key, userId)`: outsiders cannot derive
///   a rescuer's token from their user id and track the phone. Without a key
///   it is a plain hash, and anyone who knows the id can compute it.
///
/// The same 6 bytes travel three ways: Android service data, the iOS local
/// name (8 base64url characters — iOS leaves exactly that much room next to
/// a 128-bit service UUID; a longer name is cut and could not be read), and
/// the identity a central writes first on every link it opens ([identity]).
///
/// Advertisements are unauthenticated by nature: a token can be copied and
/// replayed to fake presence. Presence only turns into a *named* node once
/// sealed traffic from that user has been seen.
class PeerTokens {
  /// Tokens of the network sealed with [networkKey], or of the open network
  /// when it is `null`.
  PeerTokens(List<int>? networkKey)
      : _key = networkKey == null ? null : SecretKeyData(networkKey),
        _netTagBytes = _deriveNetTag(networkKey) {
    netTag = _hex(_netTagBytes);
  }

  /// Token length in bytes.
  static const length = 4;

  /// Version byte in front of tag and token in Android service data.
  static const dataVersion = 4;

  /// Length of the iOS local name: base64url of tag + token, no padding.
  static const nameLength = 8;

  static final _hmac = DartHmac.sha256();
  static const _sha = DartSha256();

  final SecretKeyData? _key;
  final List<int> _netTagBytes;
  final _cache = <String, List<int>>{};

  /// This network's tag as 4 lowercase hex digits.
  late final String netTag;

  /// The token of [userId] as 8 lowercase hex digits.
  String of(String userId) => _hex(bytesOf(userId));

  /// The token of [userId] as bytes.
  List<int> bytesOf(String userId) {
    final hit = _cache[userId];
    if (hit != null) return hit;
    // Peers choose the ids we hash: bound the cache instead of trusting them.
    if (_cache.length >= 2048) _cache.clear();
    return _cache[userId] = _derive('peer:$userId').sublist(0, length);
  }

  /// Network tag and token of [userId] (6 bytes).
  List<int> identity(String userId) => [..._netTagBytes, ...bytesOf(userId)];

  /// Service data advertised on Android for [userId].
  List<int> serviceData(String userId) => [dataVersion, ...identity(userId)];

  /// Local name advertised on iOS for [userId].
  String advertisedName(String userId) => base64Url.encode(identity(userId));

  /// Extracts the network tag and token from an advertisement: Android peers
  /// put them in the service data of the mesh service, iOS peers in the
  /// local name. A name is read only when the advertisement also lists the
  /// mesh service ([hasService]): any device can be called eight letters.
  /// Returns `null` when the advertisement carries none (e.g. an iOS app in
  /// the background, whose name iOS strips) or is from another version.
  static ({String net, String token})? parse({
    required String name,
    List<int>? serviceData,
    bool hasService = false,
  }) {
    if (serviceData != null &&
        serviceData.length == 1 + 2 + length &&
        serviceData[0] == dataVersion) {
      return fromIdentity(serviceData.sublist(1));
    }
    if (hasService && name.length == nameLength && _base64Url.hasMatch(name)) {
      try {
        return fromIdentity(base64Url.decode(name));
      } on FormatException {
        return null;
      }
    }
    return null;
  }

  /// Splits a 6-byte identity into network tag and token (hex).
  static ({String net, String token})? fromIdentity(List<int> bytes) =>
      bytes.length == 2 + length
          ? (net: _hex(bytes.sublist(0, 2)), token: _hex(bytes.sublist(2)))
          : null;

  static final _base64Url = RegExp(r'^[A-Za-z0-9_-]+$');

  List<int> _derive(String label) {
    final key = _key;
    final data = utf8.encode('flutter_mesh_network/$label');
    return key == null
        ? _sha.hashSync(data).bytes
        : _hmac
            .calculateMacSync(data, secretKeyData: key, nonce: const []).bytes;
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
