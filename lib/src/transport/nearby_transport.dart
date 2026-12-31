import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../config.dart';
import '../logger.dart';
import '../models/enums.dart';
import '../models/mesh_message.dart';
import '../protocol/codec.dart';
import '../protocol/frame.dart';
import 'transport.dart';

/// Wi-Fi Aware (Android) / MultipeerConnectivity (iOS) transport.
///
/// Experimental: only links devices of the same platform and has not been
/// verified on physical devices; opt in through [MeshConfig.transports].
/// Frames travel base64-encoded over the native string channel, so sealing
/// and validation are the same as on BLE.
class NearbyTransport implements MeshTransport {
  /// Creates the transport; nothing runs until [start]. Throws
  /// [ArgumentError] for a [MeshConfig.serviceName] the platforms refuse.
  NearbyTransport(this._config, this._codec) {
    final name = _config.serviceName;
    if (!RegExp(r'^[a-z0-9-]{1,15}$').hasMatch(name) ||
        !name.contains(RegExp('[a-z]')) ||
        name.startsWith('-') ||
        name.endsWith('-') ||
        name.contains('--')) {
      throw ArgumentError.value(
          name,
          'serviceName',
          'Must be 1–15 lowercase letters, digits or hyphens, with a letter, '
              'no hyphen at either end and no two hyphens in a row');
    }
  }

  static const _channel = MethodChannel('flutter_mesh_network/nearby');

  /// The transport the native side reports to: the one started last.
  static NearbyTransport? _listener;

  /// What the app's platform setup lacks for this transport under
  /// [serviceName] (Android: manifest permissions; iOS: the Bonjour service
  /// declaration in Info.plist), or `null` when nothing is known to be wrong.
  static Future<String?> setupProblem(String serviceName) async {
    try {
      return await _channel
          .invokeMethod<String>('setupProblem', {'serviceName': serviceName});
    } catch (_) {
      // No native side to ask (tests, desktop): nothing known to be wrong.
      return null;
    }
  }

  final MeshConfig _config;
  final MeshCodec _codec;
  final _messages = StreamController<MeshMessage>.broadcast();
  final _sightings = StreamController<PeerSighting>.broadcast();

  // [isActive]'s inputs report every change on [activity].
  bool _publishingNow = false;
  bool get _publishing => _publishingNow;
  set _publishing(bool value) {
    _publishingNow = value;
    _reportActivity();
  }

  bool _subscribingNow = false;
  bool get _subscribing => _subscribingNow;
  set _subscribing(bool value) {
    _subscribingNow = value;
    _reportActivity();
  }

  final _activity = StreamController<bool>.broadcast();
  bool _wasActive = false;

  void _reportActivity() {
    final now = isActive;
    if (now == _wasActive || _activity.isClosed) return;
    _wasActive = now;
    _activity.add(now);
  }

  @override
  TransportType get type => TransportType.nearby;

  @override
  bool get isActive => _publishing || _subscribing;

  @override
  Stream<bool> get activity => _activity.stream;

  @override
  Stream<MeshMessage> get messages => _messages.stream;

  @override
  Stream<PeerSighting> get sightings => _sightings.stream;

  @override
  Future<bool> start({required String userId}) async {
    try {
      if (await _channel.invokeMethod<bool>(
              'isAvailable', {'logging': MeshLogger.enabled}) !=
          true) {
        MeshLogger.nearby('Nearby not available');
        return false;
      }
      _listener = this;
      _channel.setMethodCallHandler(_onNative);
      // Discovery carries only the user id; names and positions travel
      // inside (sealable) messages.
      _publishing = await _channel.invokeMethod<bool>('publish', {
            'serviceName': _config.serviceName,
            'userId': userId,
          }) ??
          false;
      _subscribing = await _channel.invokeMethod<bool>(
              'subscribe', {'serviceName': _config.serviceName}) ??
          false;
    } on MissingPluginException {
      MeshLogger.nearby('Nearby not available on this platform');
      return false;
    } catch (e) {
      MeshLogger.error('Nearby', 'Start failed (${e.runtimeType})');
      return false;
    }
    MeshLogger.nearby('Nearby started (pub: $_publishing, sub: $_subscribing)');
    return isActive;
  }

  @override
  Future<Set<String>> broadcast(MeshMessage message,
      {Set<String> delivered = const {}}) async {
    if (!isActive) return const {};
    try {
      final peers = await _channel.invokeMethod<List<dynamic>>('getPeers');
      if (peers == null || peers.isEmpty) return const {};
      final skip = {...message.visitedNodes, ...delivered};
      final data = base64.encode(_codec.encode(message));
      final accepted = <String>{};
      for (final peer in peers) {
        if (peer is! Map) continue;
        final id = peer['id'];
        if (id is! String || skip.contains(id)) continue;
        final ok = await _channel
            .invokeMethod<bool>('sendMessage', {'peerId': id, 'data': data});
        if (ok == true) accepted.add(id);
      }
      return accepted;
    } catch (e) {
      MeshLogger.error('Nearby', 'Broadcast failed (${e.runtimeType})');
      return const {};
    }
  }

  @override
  void setUrgentDiscovery(bool urgent) {
    // Wi-Fi Aware / MPC discovery is not duty-cycled by this layer.
  }

  @override
  Future<void> stop() async {
    try {
      // Discovery, sessions and peers: nothing may answer or reconnect
      // once the mesh is stopped.
      await _channel.invokeMethod<void>('stop');
    } catch (_) {}
    _publishing = false;
    _subscribing = false;
    MeshLogger.nearby('Nearby stopped');
  }

  @override
  Future<void> dispose() async {
    await stop();
    // Not a successor's handler: one may have started meanwhile.
    if (identical(_listener, this)) {
      _listener = null;
      _channel.setMethodCallHandler(null);
    }
    await _messages.close();
    await _sightings.close();
    await _activity.close();
  }

  Future<void> _onNative(MethodCall call) async {
    final args = call.arguments;
    switch (call.method) {
      case 'onPeerDiscovered':
        if (args is! Map) return;
        final id = args['id'], name = args['name'];
        if (id is! String || id.isEmpty || _sightings.isClosed) return;
        _sightings.add(PeerSighting(
          transport: TransportType.nearby,
          userId: id,
          name: name is String ? name : null,
        ));
      case 'onMessageReceived':
        if (args is! String || args.length > 4 * Frame.maxBodyLength) return;
        try {
          for (final body in FrameReader().add(base64.decode(args))) {
            final message = _codec.decode(body);
            if (message != null && !_messages.isClosed) _messages.add(message);
          }
        } on FormatException {
          MeshLogger.nearby('Rejected a malformed message');
        }
      case 'onAvailabilityChanged':
        // The radio went away (false), or came back and the native side
        // took discovery up again (true).
        _publishing = args == true;
        _subscribing = args == true;
    }
  }
}
