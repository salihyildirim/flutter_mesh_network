/// The type of a mesh message.
///
/// Determines how the mesh network prioritizes and routes the message.
enum MessageType {
  /// Free-form text message between users.
  text,

  /// Location coordinate update (latitude/longitude).
  location,

  /// Emergency distress signal — highest priority, longest TTL.
  sos,

  /// Cancellation of a previous SOS (see [MeshNetwork.cancelSos]).
  sosCancel,

  /// Periodic heartbeat with position data.
  beacon,

  /// Application-defined coordination command (see
  /// [MeshNetwork.sendCommand]).
  command,
}

/// Priority level of a mesh message.
///
/// Higher priority messages are forwarded first and may use
/// more aggressive (power-hungry) transports.
enum MessagePriority {
  /// Background — forwarded only when convenient.
  low,

  /// Default priority for regular messages.
  normal,

  /// Elevated — forwarded ahead of normal traffic.
  high,

  /// Emergency — uses all available transports immediately.
  critical,
}

/// Available transport layers for mesh communication.
enum TransportType {
  /// Bluetooth Low Energy: works between Android and iOS. Range is tens of
  /// metres in the open and a few metres through concrete.
  ble,

  /// Wi-Fi Aware on Android / MultipeerConnectivity on iOS. Longer range
  /// and higher bandwidth, but only between devices of the same platform.
  nearby,
}

/// Strategy that governs which of the configured transports carry a
/// message and how often undelivered messages are retried.
enum TransportStrategy {
  /// Battery saver: BLE only, slow retries.
  lowPower,

  /// Default: BLE, plus nearby for location traffic when enabled.
  balanced,

  /// Every configured transport, faster retries.
  maxPerformance,

  /// Every configured transport, fastest retries, no power limits.
  emergency,
}

/// State of the device's Bluetooth radio (see `MeshNetwork.radioState`).
enum RadioState {
  /// Bluetooth is on.
  on,

  /// Bluetooth is off (or switching).
  off,

  /// The app may not use Bluetooth (permission denied in Settings).
  unauthorized,

  /// The device has no usable Bluetooth stack.
  unavailable,
}

/// Role of a node in the mesh network.
enum NodeRole {
  /// General volunteer assisting in the field.
  volunteer,

  /// Incident commander coordinating the operation.
  commander,

  /// Team lead managing a group of field workers.
  teamLead,

  /// Search-and-rescue field operator.
  searcher,

  /// Medical responder providing first aid or triage.
  medic,

  /// Civilian or bystander in the affected area.
  civilian,
}

/// Current operational status of a node.
enum NodeStatus {
  /// Node is online and operating normally.
  active,

  /// Node has gone offline or is unreachable.
  inactive,

  /// Node has triggered an SOS distress signal.
  sos,

  /// Node is trapped under rubble and needs rescue.
  underRubble,
}
