/// The type of a mesh message.
///
/// Stored by index: new values are added at the end.
enum MessageType {
  /// Free-form text message between users ([MeshNetwork.sendText]).
  text,

  /// Not sent by this version: positions travel as [beacon]. Kept so that
  /// history stored by 0.1.x keeps its meaning.
  location,

  /// Emergency distress signal — highest priority, longest TTL
  /// ([MeshNetwork.sendSos]).
  sos,

  /// Cancellation of a previous SOS (see [MeshNetwork.cancelSos]).
  sosCancel,

  /// The sender's position, of local interest only
  /// ([MeshNetwork.broadcastLocation]).
  beacon,

  /// Application-defined coordination command (see
  /// [MeshNetwork.sendCommand]).
  command,
}

/// Priority level of a mesh message.
///
/// Radio work runs by priority: a more urgent message overtakes the ones
/// queued before it. Stored by index: new values are added at the end.
enum MessagePriority {
  /// Background: waits for the next ordinary scan window instead of keeping
  /// the radio hunting for peers.
  low,

  /// Default priority for regular messages.
  normal,

  /// Elevated — goes out ahead of normal traffic.
  high,

  /// Emergency: every running transport at once, ahead of everything else,
  /// and not held back by a peer's back-off.
  critical,
}

/// Available transport layers for mesh communication. Stored by index: new
/// values are added at the end.
enum TransportType {
  /// Bluetooth Low Energy: works between Android and iOS. Range is tens of
  /// metres in the open and a few metres through concrete.
  ble,

  /// Wi-Fi Aware on Android / MultipeerConnectivity on iOS, only between
  /// devices of the same platform.
  ///
  /// **Experimental**: opt-in, and not yet verified on physical devices.
  nearby,
}

/// Strategy that governs which of the configured transports carry a
/// message and how often undelivered messages are retried.
enum TransportStrategy {
  /// Battery saver: BLE only, slow retries.
  lowPower,

  /// Default: every configured transport, moderate retries.
  balanced,

  /// Every configured transport, faster retries.
  maxPerformance,

  /// Every configured transport, fastest retries. Below 15 % battery
  /// retries slow down as with every other strategy.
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

/// What a node last said about itself. Whether it is still around is a
/// separate question: see `MeshNode.isOnline` and `MeshNode.lastSighted`.
/// Stored by index: new values are added at the end.
enum NodeStatus {
  /// Nothing special.
  active,

  /// The node sent an SOS and has not cancelled it.
  sos,
}
