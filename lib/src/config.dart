import 'package:flutter/foundation.dart';

import 'models/enums.dart';

/// Configuration for a [MeshNetwork] instance.
///
/// All values have sensible defaults for search-and-rescue scenarios.
/// Override individual fields via the constructor or [copyWith].
///
/// ```dart
/// final config = MeshConfig(
///   serviceName: 'my-app',
///   networkKey: myTeamKey, // 32 random bytes shared by the team
/// );
/// ```
@immutable
class MeshConfig {
  // ---------------------------------------------------------------------------
  // Identity
  // ---------------------------------------------------------------------------

  /// Service name used by the [TransportType.nearby] transport only: 1–15
  /// lowercase letters, digits and hyphens, with at least one letter, no
  /// hyphen at either end and no two in a row (a Bonjour service type on
  /// iOS, the Wi-Fi Aware service name on Android). Devices find each other
  /// only under the same name. BLE does not use it; with the nearby
  /// transport an invalid name throws when the network is created.
  final String serviceName;

  // ---------------------------------------------------------------------------
  // Transports
  // ---------------------------------------------------------------------------

  /// Transports the mesh may use.
  ///
  /// Defaults to BLE only: it is the one radio that works between Android
  /// and iOS. [TransportType.nearby] (Wi-Fi Aware on Android,
  /// MultipeerConnectivity on iOS) is experimental, only links devices of
  /// the same platform and needs extra platform setup — see the README
  /// before enabling it.
  final Set<TransportType> transports;

  /// GATT service UUID used for mesh communication, in full 128-bit form
  /// (`xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx`; anything else throws when the
  /// network is created). Only devices using the same UUID see each other.
  ///
  /// The default is the public Nordic UART Service UUID, which unrelated
  /// gadgets advertise too. Generate your own pair (this and
  /// [bleTxCharUuid]) for a real app.
  final String bleServiceUuid;

  /// GATT characteristic UUID that peers write mesh frames to, in full
  /// 128-bit form.
  final String bleTxCharUuid;

  /// Duration of a single duty-cycled BLE scan window.
  final Duration bleScanDuration;

  /// Interval between consecutive BLE scan windows.
  final Duration bleRescanInterval;

  /// Whether this app is covered by a commercial `flutter_blue_plus` license.
  ///
  /// The BLE transport is built on `flutter_blue_plus`, which is free for
  /// personal, nonprofit and educational use and needs a paid commercial
  /// license for any for-profit use (see its LICENSE). This package declares
  /// one or the other to `flutter_blue_plus` on your behalf every time it
  /// connects: nonprofit by default, commercial when this is `true`. Set it
  /// truthfully; it changes nothing else.
  final bool commercialBleLicense;

  // ---------------------------------------------------------------------------
  // Security
  // ---------------------------------------------------------------------------

  /// Optional 32-byte network key.
  ///
  /// When set, every message is sealed with AES-256-GCM before it leaves
  /// the device: outsiders can neither read the traffic (names, positions,
  /// payloads) nor inject or alter messages. Devices with a different key
  /// — or none — are ignored, and they cannot read this network. The key
  /// also derives the network tag and peer tokens in Bluetooth
  /// advertisements, so over Bluetooth other networks are not even written
  /// to.
  ///
  /// Without a key, traffic is plain JSON that any nearby BLE device can
  /// read and forge. A key of any other length throws when the network is
  /// created.
  final List<int>? networkKey;

  /// How far apart two devices' clocks may be.
  ///
  /// A message created more than [maxTtl] + [maxClockSkew] ago — or more
  /// than [maxClockSkew] in the future — by the receiver's clock is
  /// rejected, which bounds how long a captured frame can be replayed:
  /// that long whatever the message's own lifetime was.
  /// Devices whose clocks differ by more than this cannot exchange
  /// messages; one hour tolerates hand-set clocks after a disaster.
  final Duration maxClockSkew;

  // ---------------------------------------------------------------------------
  // Mesh routing
  // ---------------------------------------------------------------------------

  /// Maximum number of hops this node relays a message over. A message that
  /// already travelled further is still delivered to its recipient, just
  /// not relayed again.
  final int maxHops;

  /// Time-to-live for regular messages.
  final Duration messageTtl;

  /// Time-to-live for SOS messages (typically longer).
  final Duration sosTtl;

  /// Time-to-live for commands ([MeshNetwork.sendCommand]).
  final Duration commandTtl;

  /// Upper bound for a message payload in UTF-8 bytes. Larger outgoing
  /// payloads throw [ArgumentError]; larger incoming ones are dropped.
  final int maxPayloadBytes;

  /// Initial transport strategy.
  final TransportStrategy strategy;

  // ---------------------------------------------------------------------------
  // Storage
  // ---------------------------------------------------------------------------

  /// Whether messages and known nodes are kept in a local SQLite database
  /// (history via [MeshNetwork.getMessages], nodes across restarts,
  /// duplicate detection and store-and-forward across restarts).
  ///
  /// Turn off when the app keeps its own records or must not leave
  /// plaintext copies of names, positions and payloads on disk; everything
  /// then lives in memory only. After a restart the phones around do not
  /// hand over again what they already gave this user.
  final bool persistData;

  /// SQLite database file name.
  final String databaseName;

  /// Duration after which stale nodes are purged from the database.
  final Duration staleNodeThreshold;

  // ---------------------------------------------------------------------------
  // Logging
  // ---------------------------------------------------------------------------

  /// When `true`, the library logs through `dart:developer` (and native
  /// logcat / os_log). Logs carry types, sizes and error classes — never
  /// message payloads, names, ids or positions.
  final bool enableLogging;

  /// Creates a configuration. Every value has a default; the ones a real app
  /// sets are [networkKey] (encryption) and its own [bleServiceUuid] /
  /// [bleTxCharUuid] pair.
  const MeshConfig({
    this.serviceName = 'mesh-net',
    this.transports = const {TransportType.ble},
    this.bleServiceUuid = '6e400001-b5a3-f393-e0a9-e50e24dcca9e',
    this.bleTxCharUuid = '6e400002-b5a3-f393-e0a9-e50e24dcca9e',
    this.bleScanDuration = const Duration(seconds: 10),
    this.bleRescanInterval = const Duration(seconds: 30),
    this.commercialBleLicense = false,
    this.networkKey,
    this.maxClockSkew = const Duration(hours: 1),
    this.maxHops = 10,
    this.messageTtl = const Duration(hours: 6),
    this.sosTtl = const Duration(hours: 24),
    this.commandTtl = const Duration(minutes: 10),
    this.maxPayloadBytes = 16 * 1024,
    this.strategy = TransportStrategy.balanced,
    this.persistData = true,
    this.databaseName = 'mesh_network.db',
    this.staleNodeThreshold = const Duration(days: 7),
    this.enableLogging = kDebugMode,
  })  : assert(serviceName.length <= 15,
            'serviceName must be ≤ 15 characters (required by MPC / NSD)'),
        assert(maxHops > 0 && maxHops <= 32, 'maxHops must be within 1–32'),
        assert(maxPayloadBytes > 0 && maxPayloadBytes <= 48 * 1024,
            'maxPayloadBytes must be within 1 B – 48 KiB');

  /// The longest time-to-live any message may carry — the longest of
  /// [messageTtl], [sosTtl] and [commandTtl]; incoming messages asking for
  /// more are clamped.
  Duration get maxTtl {
    final longest = sosTtl > messageTtl ? sosTtl : messageTtl;
    return commandTtl > longest ? commandTtl : longest;
  }

  /// How long a message id is remembered and a stored message kept: the
  /// longest a frame could be accepted after it was created.
  Duration get maxAge => maxTtl + maxClockSkew;

  /// Returns a copy of this configuration with the given fields replaced.
  MeshConfig copyWith({
    String? serviceName,
    Set<TransportType>? transports,
    String? bleServiceUuid,
    String? bleTxCharUuid,
    Duration? bleScanDuration,
    Duration? bleRescanInterval,
    bool? commercialBleLicense,
    List<int>? networkKey,
    Duration? maxClockSkew,
    int? maxHops,
    Duration? messageTtl,
    Duration? sosTtl,
    Duration? commandTtl,
    int? maxPayloadBytes,
    TransportStrategy? strategy,
    bool? persistData,
    String? databaseName,
    Duration? staleNodeThreshold,
    bool? enableLogging,
  }) {
    return MeshConfig(
      serviceName: serviceName ?? this.serviceName,
      transports: transports ?? this.transports,
      bleServiceUuid: bleServiceUuid ?? this.bleServiceUuid,
      bleTxCharUuid: bleTxCharUuid ?? this.bleTxCharUuid,
      bleScanDuration: bleScanDuration ?? this.bleScanDuration,
      bleRescanInterval: bleRescanInterval ?? this.bleRescanInterval,
      commercialBleLicense: commercialBleLicense ?? this.commercialBleLicense,
      networkKey: networkKey ?? this.networkKey,
      maxClockSkew: maxClockSkew ?? this.maxClockSkew,
      maxHops: maxHops ?? this.maxHops,
      messageTtl: messageTtl ?? this.messageTtl,
      sosTtl: sosTtl ?? this.sosTtl,
      commandTtl: commandTtl ?? this.commandTtl,
      maxPayloadBytes: maxPayloadBytes ?? this.maxPayloadBytes,
      strategy: strategy ?? this.strategy,
      persistData: persistData ?? this.persistData,
      databaseName: databaseName ?? this.databaseName,
      staleNodeThreshold: staleNodeThreshold ?? this.staleNodeThreshold,
      enableLogging: enableLogging ?? this.enableLogging,
    );
  }
}
