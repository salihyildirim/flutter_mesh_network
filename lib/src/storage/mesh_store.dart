import '../models/enums.dart';
import '../models/mesh_message.dart';
import '../models/mesh_node.dart';

/// What the router keeps: message history (duplicate detection and
/// store-and-forward across restarts) and the last known state of nodes.
abstract interface class MeshStore {
  /// Stores [message]; returns `false` when a message with its id exists.
  Future<bool> insertMessage(MeshMessage message);

  /// Whether a message with [id] is stored.
  @Deprecated('The mesh does not call it: insertMessage answers the '
      'question. Will be removed in 0.3.0.')
  Future<bool> messageExists(String id);

  /// Most recent messages first, optionally filtered by [types] (text and
  /// SOS when `null`).
  Future<List<MeshMessage>> getMessages({
    int limit = 100,
    List<MessageType>? types,
  });

  /// Messages whose lifetime has not ended at [now], highest priority and
  /// newest first: what a restarted node keeps offering to peers.
  Future<List<MeshMessage>> getLiveMessages(DateTime now, {int limit = 200});

  /// Deletes messages created before [cutoff] (by the sender's clock);
  /// returns how many. Rows live past their expiry so a replayed copy is
  /// still recognised until it could no longer be accepted at all.
  Future<int> deleteMessagesCreatedBefore(DateTime cutoff);

  /// Stores [node], replacing what was known under its id.
  Future<void> upsertNode(MeshNode node);

  /// Every stored node.
  Future<List<MeshNode>> getAllNodes();

  /// Deletes nodes not seen since [cutoff]; returns how many.
  Future<int> deleteNodesSeenBefore(DateTime cutoff);

  /// Releases the store. Nothing is read or written afterwards.
  Future<void> close();
}

/// Keeps everything in memory: nothing touches the disk. Survives
/// `stop()`/`start()` within a process, not an app restart.
class MemoryMeshStore implements MeshStore {
  /// An empty store that keeps at most [maxMessages] messages.
  MemoryMeshStore({this.maxMessages = 2000});

  /// Beyond this many the least urgent message goes, of those the one that
  /// expires soonest: position beacons before a text, an alarm last.
  final int maxMessages;

  final _messages = <String, MeshMessage>{};
  final _nodes = <String, MeshNode>{};

  @override
  Future<bool> insertMessage(MeshMessage message) async {
    if (_messages.containsKey(message.id)) return false;
    _messages[message.id] = message;
    if (_messages.length > maxMessages) {
      var least = _messages.values.first;
      for (final m in _messages.values) {
        final p = m.priority.index.compareTo(least.priority.index);
        if (p < 0 || (p == 0 && m.expiresAt.isBefore(least.expiresAt))) {
          least = m;
        }
      }
      _messages.remove(least.id);
    }
    return true;
  }

  @override
  Future<bool> messageExists(String id) async => _messages.containsKey(id);

  @override
  Future<List<MeshMessage>> getMessages({
    int limit = 100,
    List<MessageType>? types,
  }) async {
    final wanted = types ?? const [MessageType.text, MessageType.sos];
    final list = _messages.values.where((m) => wanted.contains(m.type)).toList()
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list.take(limit).toList();
  }

  @override
  Future<List<MeshMessage>> getLiveMessages(DateTime now,
      {int limit = 200}) async {
    final list = _messages.values.where((m) => !m.isExpiredAt(now)).toList()
      ..sort((a, b) {
        final p = b.priority.index.compareTo(a.priority.index);
        return p != 0 ? p : b.createdAt.compareTo(a.createdAt);
      });
    return list.take(limit).toList();
  }

  @override
  Future<int> deleteMessagesCreatedBefore(DateTime cutoff) async {
    final before = _messages.length;
    _messages.removeWhere((_, m) => m.createdAt.isBefore(cutoff));
    return before - _messages.length;
  }

  @override
  Future<void> upsertNode(MeshNode node) async => _nodes[node.id] = node;

  @override
  Future<List<MeshNode>> getAllNodes() async => _nodes.values.toList();

  @override
  Future<int> deleteNodesSeenBefore(DateTime cutoff) async {
    final before = _nodes.length;
    _nodes.removeWhere((_, n) => n.lastSeen.isBefore(cutoff));
    return before - _nodes.length;
  }

  @override
  Future<void> close() async {
    _messages.clear();
    _nodes.clear();
  }
}
