import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import '../config.dart';
import '../logger.dart';
import '../models/mesh_message.dart';
import 'frame.dart';

/// Turns messages into frames and back.
///
/// Body layout: one kind byte, then either the message as UTF-8 JSON
/// ([_plain]) or — with a network key — nonce, AES-256-GCM ciphertext and
/// tag ([_sealed]). A keyed codec accepts only sealed bodies (no downgrade
/// to plaintext); an unkeyed codec cannot read sealed ones.
///
/// Custom transports encode outgoing messages with [encode] and hand every
/// received frame body to [decode]; nothing else is needed to interoperate
/// with the built-in transports.
class MeshCodec {
  /// Throws [ArgumentError] when [MeshConfig.networkKey] is not 32 bytes:
  /// a wrong key must fail loudly, not produce a silently dead mesh.
  MeshCodec(MeshConfig config)
      : _key = config.networkKey == null
            ? null
            : SecretKeyData(
                List<int>.unmodifiable(_checkKey(config.networkKey!))),
        _maxTtl = config.maxTtl,
        _maxClockSkew = config.maxClockSkew,
        _maxPayloadBytes = config.maxPayloadBytes;

  static List<int> _checkKey(List<int> key) {
    if (key.length != 32) {
      throw ArgumentError.value(
          key.length, 'networkKey', 'Must be exactly 32 bytes');
    }
    return key;
  }

  static const _plain = 0x00;
  static const _sealed = 0x01;
  static const _nonceLength = 12;
  static const _macLength = 16;

  /// Binds ciphertexts to this protocol: a sealed body cannot be replayed
  /// into another protocol that happens to share the key.
  static final _aad = utf8.encode('flutter_mesh_network/2');

  static final _gcm = DartAesGcm.with256bits();

  final SecretKeyData? _key;
  final Duration _maxTtl;
  final Duration _maxClockSkew;
  final int _maxPayloadBytes;

  /// Whether traffic is sealed with a network key.
  bool get isSealed => _key != null;

  /// Encodes [message] into a frame ready for a transport.
  Uint8List encode(MeshMessage message, {DateTime? now}) {
    final json = utf8.encode(jsonEncode(message.toWire(now ?? DateTime.now())));
    final key = _key;
    if (key == null) return Frame.wrap([_plain, ...json]);
    final box = _gcm.encryptSync(json, secretKeyData: key, aad: _aad);
    return Frame.wrap(
        [_sealed, ...box.nonce, ...box.cipherText, ...box.mac.bytes]);
  }

  /// Decodes a frame body received from a peer, or returns `null` when it
  /// is malformed, forged, sealed with another key, too old, or otherwise
  /// invalid. Never throws: everything a peer sends is untrusted.
  MeshMessage? decode(List<int> body, {DateTime? receivedAt}) {
    try {
      if (body.isEmpty) return null;
      final key = _key;
      final List<int> json;
      if (key == null) {
        if (body[0] != _plain) return null;
        json = Uint8List.sublistView(Uint8List.fromList(body), 1);
      } else {
        if (body[0] != _sealed || body.length < 1 + _nonceLength + _macLength) {
          return null;
        }
        final bytes = Uint8List.fromList(body);
        final macStart = bytes.length - _macLength;
        json = _gcm.decryptSync(
          SecretBox(
            Uint8List.sublistView(bytes, 1 + _nonceLength, macStart),
            nonce: Uint8List.sublistView(bytes, 1, 1 + _nonceLength),
            mac: Mac(Uint8List.sublistView(bytes, macStart)),
          ),
          secretKeyData: key,
          aad: _aad,
        );
      }
      final map = jsonDecode(utf8.decode(json));
      if (map is! Map<String, dynamic>) return null;
      try {
        return MeshMessage.fromWire(
          map,
          receivedAt: receivedAt ?? DateTime.now(),
          maxTtl: _maxTtl,
          maxClockSkew: _maxClockSkew,
          maxPayloadBytes: _maxPayloadBytes,
        );
      } on FormatException catch (e) {
        // Why a readable message was refused (clocks apart, a larger payload
        // limit on the other phone) is what an integrator needs to know.
        // These texts are fixed: nothing of the message is in them.
        MeshLogger.mesh('Rejected a message: ${e.message}');
        return null;
      }
    } on Object {
      return null;
    }
  }
}
