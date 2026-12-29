/// Message ids remembered until the moment a copy could no longer be
/// accepted anyway (`createdAt + MeshConfig.maxAge`), so a captured frame
/// cannot be replayed into a node that merely forgot it.
///
/// Duplicate detection must be synchronous — two copies of one message
/// arriving over two links at once must not both pass an asynchronous
/// database check — and it must not grow without bound: beyond [capacity]
/// the ids closest to expiry go first.
class SeenIds {
  /// Remembers at most [capacity] ids.
  SeenIds(this.capacity) : assert(capacity > 0);

  /// The most ids remembered at once.
  final int capacity;
  final _until = <String, int>{};

  /// Records [id] until [until]; returns `false` when it is already
  /// remembered (and not yet forgotten).
  bool add(String id, DateTime until, {required DateTime now}) {
    final cur = _until[id];
    if (cur != null && cur > now.millisecondsSinceEpoch) return false;
    if (cur == null && _until.length >= capacity) _makeRoom(now);
    _until[id] = until.millisecondsSinceEpoch;
    return true;
  }

  /// Whether [id] is remembered at [now].
  bool contains(String id, {required DateTime now}) {
    final cur = _until[id];
    return cur != null && cur > now.millisecondsSinceEpoch;
  }

  /// How many ids are held, expired ones included until room is needed.
  int get length => _until.length;

  /// Forgets everything.
  void clear() => _until.clear();

  void _makeRoom(DateTime now) {
    final t = now.millisecondsSinceEpoch;
    _until.removeWhere((_, u) => u <= t);
    if (_until.length < capacity) return;
    // Still full: drop the ids that would be forgotten soonest.
    final soonest = _until.entries.toList()
      ..sort((a, b) => a.value.compareTo(b.value));
    for (final e in soonest.take(capacity ~/ 10 + 1)) {
      _until.remove(e.key);
    }
  }
}
