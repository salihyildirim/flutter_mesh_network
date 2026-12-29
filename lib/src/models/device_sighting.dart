/// A single raw BLE advertisement sighting, emitted while device
/// scanning is enabled (see `MeshNetwork.startDeviceScan`).
///
/// This is deliberately a thin measurement record: identity clustering,
/// filtering, and any person/infrastructure interpretation are the
/// consumer's responsibility.
class DeviceSighting {
  /// Advertised address. Randomized by modern devices — the same
  /// physical device WILL appear under multiple ids over time.
  final String id;

  /// Advertised local name; often empty.
  final String name;

  /// Received signal strength in dBm.
  final int rssi;

  /// Whether the device advertises the mesh service
  /// (`MeshConfig.bleServiceUuid`) — of this network or of another one.
  final bool isMeshPeer;

  /// When the advertisement was received.
  final DateTime timestamp;

  /// Creates a sighting record.
  const DeviceSighting({
    required this.id,
    required this.name,
    required this.rssi,
    required this.isMeshPeer,
    required this.timestamp,
  });

  @override
  String toString() =>
      'DeviceSighting($id${name.isEmpty ? '' : ' "$name"'} ${rssi}dBm)';
}
