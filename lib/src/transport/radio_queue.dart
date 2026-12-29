import 'dart:async';

/// Serialises radio work and runs the most urgent job first.
///
/// Two BLE operations in flight at once make one tear the connection
/// down under the other, and the message dies mid-write. Strict
/// serialisation fixes that — but plain FIFO would park an SOS behind
/// routine beacon traffic, so jobs are ordered by priority, and by
/// arrival within the same priority.
class RadioQueue {
  final _pending = <_Job>[];
  var _seq = 0;
  var _busy = false;

  /// Whether a job of higher priority than [priority] is waiting: a long
  /// running job can yield the radio between its steps.
  bool hasWaitingAbove(int priority) =>
      _pending.any((j) => j.priority > priority);

  /// Runs [job] once the radio is free; higher [priority] goes first.
  /// Completes with whatever [job] returns or throws.
  Future<T> run<T>(int priority, Future<T> Function() job) {
    final completer = Completer<T>();
    _pending.add(_Job(priority, _seq++, () async {
      try {
        completer.complete(await job());
      } catch (error, stack) {
        completer.completeError(error, stack);
      }
    }));
    unawaited(_drain());
    return completer.future;
  }

  Future<void> _drain() async {
    if (_busy) return;
    _busy = true;
    try {
      while (_pending.isNotEmpty) {
        // Re-ordered every round: a critical job queued while the radio
        // was busy must not wait behind the low-priority ones ahead
        // of it.
        _pending.sort((a, b) => a.priority != b.priority
            ? b.priority.compareTo(a.priority)
            : a.seq.compareTo(b.seq));
        await _pending.removeAt(0).run();
      }
    } finally {
      _busy = false;
    }
  }
}

class _Job {
  _Job(this.priority, this.seq, this.run);

  final int priority;
  final int seq;
  final Future<void> Function() run;
}
