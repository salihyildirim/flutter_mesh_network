import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart';

import '../logger.dart';
import '../models/enums.dart';
import '../models/mesh_message.dart';
import '../models/mesh_node.dart';
import 'mesh_store.dart';

/// [MeshStore] backed by SQLite (`sqflite`). Opened lazily on first use.
class SqliteMeshStore implements MeshStore {
  /// A store in the database file [databaseName].
  SqliteMeshStore(this.databaseName);

  /// File name inside the platform's database directory.
  final String databaseName;

  Future<Database>? _db;

  Future<Database> get _database => _db ??= _open();

  Future<Database> _open() async {
    final path = p.join(await getDatabasesPath(), databaseName);
    return openDatabase(
      path,
      version: 3,
      onCreate: (db, _) async {
        await _createMessages(db);
        await _createNodes(db);
        MeshLogger.storage('Database created');
      },
      onUpgrade: (db, from, to) async {
        // 0.1.x keyed nodes by rotating BLE addresses and display names, and
        // the 0.2.0 pre-releases stored other columns. Node rows are only a
        // cache of what the traffic says: start clean. Messages are kept.
        if (from < 3) {
          await db.execute('DROP TABLE IF EXISTS nodes');
          await _createNodes(db);
        }
        // What 0.1.x stored is history: sent out again it would raise an
        // SOS the user has long cancelled (0.1.x kept no cancellation).
        if (from < 2) {
          await db.execute('UPDATE messages SET expiresAt = createdAt');
        }
      },
    );
  }

  static Future<void> _createMessages(Database db) async {
    await db.execute('''
      CREATE TABLE messages (
        id            TEXT PRIMARY KEY,
        senderId      TEXT NOT NULL,
        senderName    TEXT NOT NULL,
        targetId      TEXT,
        type          INTEGER NOT NULL,
        priority      INTEGER NOT NULL,
        payload       TEXT NOT NULL,
        latitude      REAL,
        longitude     REAL,
        hopCount      INTEGER NOT NULL DEFAULT 0,
        maxHops       INTEGER NOT NULL DEFAULT 10,
        createdAt     TEXT NOT NULL,
        expiresAt     TEXT NOT NULL,
        visitedNodes  TEXT NOT NULL DEFAULT '[]'
      )
    ''');
    await db
        .execute('CREATE INDEX idx_messages_created ON messages(createdAt)');
    await db.execute('CREATE INDEX idx_messages_type ON messages(type)');
  }

  static Future<void> _createNodes(Database db) => db.execute('''
      CREATE TABLE nodes (
        id              TEXT PRIMARY KEY,
        name            TEXT NOT NULL,
        status          INTEGER NOT NULL DEFAULT 0,
        latitude        REAL,
        longitude       REAL,
        connectionType  INTEGER,
        lastSeen        TEXT NOT NULL,
        signalStrength  INTEGER NOT NULL DEFAULT 0
      )
    ''');

  @override
  Future<void> close() async {
    final db = _db;
    _db = null;
    if (db != null) await (await db).close();
  }

  // ---------------------------------------------------------------------------
  // Messages
  // ---------------------------------------------------------------------------

  @override
  Future<bool> insertMessage(MeshMessage message) async {
    final db = await _database;
    return db.transaction((txn) async {
      final existing = await txn.query('messages',
          columns: ['id'], where: 'id = ?', whereArgs: [message.id], limit: 1);
      if (existing.isNotEmpty) return false;
      await txn.insert('messages', message.toDbMap());
      return true;
    });
  }

  @override
  Future<bool> messageExists(String id) async {
    final db = await _database;
    final rows = await db.query('messages',
        columns: ['id'], where: 'id = ?', whereArgs: [id], limit: 1);
    return rows.isNotEmpty;
  }

  @override
  Future<List<MeshMessage>> getMessages({
    int limit = 100,
    List<MessageType>? types,
  }) async {
    final db = await _database;
    final wanted = types ?? const [MessageType.text, MessageType.sos];
    if (wanted.isEmpty) return const [];
    final rows = await db.query(
      'messages',
      where: 'type IN (${List.filled(wanted.length, '?').join(', ')})',
      whereArgs: [for (final t in wanted) t.index],
      orderBy: 'createdAt DESC',
      limit: limit,
    );
    return rows.map(MeshMessage.fromJson).toList();
  }

  @override
  Future<List<MeshMessage>> getLiveMessages(DateTime now,
      {int limit = 200}) async {
    final db = await _database;
    final rows = await db.query(
      'messages',
      where: 'expiresAt > ?',
      whereArgs: [now.toIso8601String()],
      orderBy: 'priority DESC, createdAt DESC',
      limit: limit,
    );
    return rows.map(MeshMessage.fromJson).toList();
  }

  @override
  Future<int> deleteMessagesCreatedBefore(DateTime cutoff) async {
    final db = await _database;
    return db.delete('messages',
        where: 'createdAt < ?', whereArgs: [cutoff.toIso8601String()]);
  }

  // ---------------------------------------------------------------------------
  // Nodes
  // ---------------------------------------------------------------------------

  @override
  Future<void> upsertNode(MeshNode node) async {
    final db = await _database;
    await db.insert('nodes', node.toDbMap(),
        conflictAlgorithm: ConflictAlgorithm.replace);
  }

  @override
  Future<List<MeshNode>> getAllNodes() async {
    final db = await _database;
    return (await db.query('nodes')).map(MeshNode.fromJson).toList();
  }

  @override
  Future<int> deleteNodesSeenBefore(DateTime cutoff) async {
    final db = await _database;
    return db.delete('nodes',
        where: 'lastSeen < ?', whereArgs: [cutoff.toIso8601String()]);
  }
}
