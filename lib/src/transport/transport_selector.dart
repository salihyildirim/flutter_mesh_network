import '../models/enums.dart';
import '../models/mesh_message.dart';

/// Decides which of the running transports carry a message, and how often
/// undelivered messages are retried.
///
/// | Situation                                   | Transports          |
/// |---------------------------------------------|---------------------|
/// | Emergency strategy or critical priority     | every running one   |
/// | Battery < 15 % or low-power strategy        | BLE only            |
/// | Otherwise                                   | every running one   |
///
/// When BLE is not running the message goes over whatever is: a message
/// is never left without a road.
class TransportSelector {
  /// Creates the (stateless) selector.
  const TransportSelector();

  static const _criticalBattery = 0.15;

  /// Returns the transports to use for [message], BLE first.
  List<TransportType> select({
    required MeshMessage message,
    required TransportStrategy strategy,
    required double? batteryLevel,
    required Set<TransportType> running,
  }) {
    final all = [
      for (final t in TransportType.values)
        if (running.contains(t)) t,
    ];
    final urgent = strategy == TransportStrategy.emergency ||
        message.priority == MessagePriority.critical;
    final saving = strategy == TransportStrategy.lowPower ||
        (batteryLevel != null && batteryLevel < _criticalBattery);
    if (!urgent && saving && running.contains(TransportType.ble)) {
      return const [TransportType.ble];
    }
    return all;
  }

  /// How often undelivered messages are retried.
  Duration retryInterval(TransportStrategy strategy, double? batteryLevel) {
    if (batteryLevel != null && batteryLevel < _criticalBattery) {
      return const Duration(seconds: 120);
    }
    return switch (strategy) {
      TransportStrategy.emergency => const Duration(seconds: 10),
      TransportStrategy.maxPerformance => const Duration(seconds: 15),
      TransportStrategy.balanced => const Duration(seconds: 30),
      TransportStrategy.lowPower => const Duration(seconds: 60),
    };
  }
}
